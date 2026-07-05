# Author: kimoto (SSRF hardening 2026-07-05)
# URI.open の代替。外部から与えられた URL を取得する際に、
# 内部/予約アドレスへの到達(SSRF)を防ぐ:
#   - scheme は http/https のみ
#   - ホストを解決し、全解決 IP が private/loopback/link-local/予約でないことを検証
#   - 検証済み IP に接続をピン留め(検証と接続の間の DNS 差し替え=rebinding を防ぐ)
#   - リダイレクトは毎ホップ再検証(上限あり)
#   - レスポンスサイズ・タイムアウト上限
require 'uri'
require 'net/http'
require 'resolv'
require 'ipaddr'

module SafeOpen
  MAX_REDIRECTS = 4
  MAX_BYTES     = 10 * 1024 * 1024
  OPEN_TIMEOUT  = 5
  READ_TIMEOUT  = 15

  # IPAddr#private?/#loopback?/#link_local? で拾えない予約レンジを補う。
  RESERVED = [
    '0.0.0.0/8',        # this-network
    '100.64.0.0/10',    # CGNAT
    '192.0.0.0/24',     # IETF protocol assignments
    '192.0.2.0/24',     # TEST-NET-1
    '198.18.0.0/15',    # benchmarking
    '198.51.100.0/24',  # TEST-NET-2
    '203.0.113.0/24',   # TEST-NET-3
    '224.0.0.0/4',      # multicast
    '240.0.0.0/4',      # reserved
    '::/128',           # unspecified
    '::ffff:0:0/96',    # IPv4-mapped
    '64:ff9b::/96',     # NAT64
    '2001:db8::/32',    # documentation
  ].map { |c| IPAddr.new(c) }

  module_function

  def blocked_ip?(ip)
    addr = IPAddr.new(ip)
    return true if addr.loopback? || addr.private? || addr.link_local?
    RESERVED.any? { |net| net.include?(addr) }
  rescue IPAddr::Error
    true # パースできない = 弾く
  end

  # ホストが IP リテラルならそれを、名前なら全 A/AAAA を返す。
  def resolve(host)
    IPAddr.new(host) # リテラルなら成功
    [host]
  rescue IPAddr::Error
    Resolv.getaddresses(host)
  end

  def fetch(url, redirects = MAX_REDIRECTS)
    raise "too many redirects" if redirects < 0
    uri = URI.parse(url)
    raise "unsupported scheme: #{uri.scheme.inspect}" unless %w[http https].include?(uri.scheme)
    host = uri.hostname # IPv6 のブラケットを外した形
    raise "missing host" if host.nil? || host.empty?

    ips = resolve(host)
    raise "cannot resolve host" if ips.nil? || ips.empty?
    ips.each { |ip| raise "blocked address: #{ip}" if blocked_ip?(ip) }
    pin = ips.find { |i| (IPAddr.new(i).ipv4? rescue false) } || ips.first

    http = Net::HTTP.new(host, uri.port)
    http.ipaddr = pin # 検証済み IP に固定(rebinding 対策)。SNI/証明書検証は host のまま。
    http.use_ssl = (uri.scheme == 'https')
    http.open_timeout = OPEN_TIMEOUT
    http.read_timeout = READ_TIMEOUT

    http.start do |conn|
      conn.request(Net::HTTP::Get.new(uri)) do |res|
        case res
        when Net::HTTPRedirection
          location = res['location'] or raise "redirect without location"
          return fetch(URI.join(url, location).to_s, redirects - 1)
        when Net::HTTPSuccess
          body = +"".b
          res.read_body do |chunk|
            body << chunk
            raise "response too large" if body.bytesize > MAX_BYTES
          end
          return body
        else
          raise "http error: #{res.code}"
        end
      end
    end
  end
end

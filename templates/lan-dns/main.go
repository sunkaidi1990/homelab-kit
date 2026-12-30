// lan-dns —— split-horizon DNS：覆盖表里的域名直接答成局域网 IP，
// 其余查询把原始报文透传给上游。
//
// 用途：上级 NAT（光猫）通常不支持 hairpin NAT（NAT 回环），
// 家里设备解析到公网 IP 再连回去会撞在光猫上被丢弃。
// 让家里设备把域名解析成局域网 IP，就走内网直连。
//
// 为什么必须跑在宿主机而不是 Docker 容器里：
// Docker Desktop 的端口转发器对 TCP 能转发局域网来源，
// 但对 UDP 不转发。放在容器里的话，宿主机 dig 得到答案，
// 局域网设备一个查询都收不到，而且不报任何错。
//
// 覆盖语义与 dnsmasq 的 address= 一致：覆盖表里的域名及其子域都命中。
package main

import (
	"flag"
	"fmt"
	"log"
	"net"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

type record struct {
	name string
	ip   net.IP
}

var (
	records  []record
	upstreams []*net.UDPAddr
	queryLog *log.Logger
	logFile  *os.File
	logMu    sync.Mutex
	qcount   int64
)

func loadRecords(path string) ([]record, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var out []record
	for _, line := range strings.Split(string(data), "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		name, ipStr, ok := strings.Cut(line, "=")
		if !ok {
			return nil, fmt.Errorf("配置行格式不对: %q（应为 域名=IP）", line)
		}
		name = strings.ToLower(strings.Trim(strings.TrimSpace(name), "."))
		ip := net.ParseIP(strings.TrimSpace(ipStr))
		if ip == nil || ip.To4() == nil {
			return nil, fmt.Errorf("%s 的 IPv4 地址无效: %q", name, ipStr)
		}
		out = append(out, record{name: name, ip: ip.To4()})
	}
	if len(out) == 0 {
		return nil, fmt.Errorf("%s 里没有一条记录", path)
	}
	return out, nil
}

// match 按 dnsmasq address= 的语义：本身或它的子域都算命中
func match(qname string) (net.IP, bool) {
	qname = strings.ToLower(strings.TrimSuffix(qname, "."))
	for _, r := range records {
		if qname == r.name || strings.HasSuffix(qname, "."+r.name) {
			return r.ip, true
		}
	}
	return nil, false
}

// question 从查询报文里取 QNAME / QTYPE；解析不了就交给上游
func question(pkt []byte) (name string, qtype uint16, qnameEnd int, ok bool) {
	if len(pkt) < 12 {
		return "", 0, 0, false
	}
	i := 12
	var sb strings.Builder
	for {
		if i >= len(pkt) {
			return "", 0, 0, false
		}
		l := int(pkt[i])
		if l == 0 {
			i++
			break
		}
		if l&0xC0 != 0 || i+1+l > len(pkt) {
			return "", 0, 0, false
		}
		sb.Write(pkt[i+1 : i+1+l])
		sb.WriteByte('.')
		i += 1 + l
	}
	if i+4 > len(pkt) {
		return "", 0, 0, false
	}
	qtype = uint16(pkt[i])<<8 | uint16(pkt[i+1])
	return strings.TrimSuffix(sb.String(), "."), qtype, i + 4, true
}

// trimHeader 清掉从查询复制来的计数：dig 之类客户端的查询带 EDNS OPT，
// ARCOUNT 是 1，但我们的应答不含那部分，留着会让解析器判成畸形报文。
// 标志位只补 QR 和 RA；RD 在 octet2 是 0x01、opcode 占 0x78，
// 别去动 opcode 那几位（写错会把查询的操作码改成 RESERVED8，严格客户端直接丢包）。
func trimHeader(out []byte) {
	out[2] |= 0x80 // QR
	out[3] |= 0x80 // RA
	out[8], out[9] = 0, 0   // NSCOUNT
	out[10], out[11] = 0, 0 // ARCOUNT
}

func answer(pkt []byte, ip net.IP, qnameEnd int) []byte {
	out := make([]byte, 0, len(pkt)+16)
	out = append(out, pkt[:qnameEnd]...) // 事务 ID + 问题段原样保留
	trimHeader(out)
	out[6], out[7] = 0, 1 // ANCOUNT = 1
	// 名称用指针指向问题段（偏移 12），TTL 取 30 秒，换内网 IP 时不至于卡缓存
	out = append(out, 0xC0, 0x0C, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00, 0x1e, 0x00, 0x04)
	out = append(out, ip...)
	return out
}

// nodata 用于 AAAA 等非 A 查询：域名存在但没有这类记录，比空转上游快，也让客户端不死等。
// 不能返回 NXDOMAIN —— 客户端会认为域名不存在。
func nodata(pkt []byte, qnameEnd int) []byte {
	out := make([]byte, qnameEnd)
	copy(out, pkt[:qnameEnd])
	trimHeader(out)
	out[6], out[7] = 0, 0
	return out
}

func forward(pkt []byte, peer string) ([]byte, string, error) {
	for _, up := range upstreams {
		conn, err := net.DialUDP("udp", nil, up)
		if err != nil {
			continue
		}
		conn.SetDeadline(time.Now().Add(3 * time.Second))
		if _, err = conn.Write(pkt); err != nil {
			conn.Close()
			continue
		}
		buf := make([]byte, 4096)
		n, err := conn.Read(buf)
		conn.Close()
		if err != nil || n < 12 {
			continue
		}
		return buf[:n], up.String(), nil
	}
	return nil, "", fmt.Errorf("所有上游都无响应")
}

func rotate() {
	if qcount%1000 != 0 || logFile == nil {
		return
	}
	st, err := logFile.Stat()
	if err != nil || st.Size() < 4<<20 {
		return
	}
	logMu.Lock()
	defer logMu.Unlock()
	name := logFile.Name()
	logFile.Close()
	os.Rename(name, name+".1")
	f, err := os.OpenFile(name, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0644)
	if err != nil {
		return
	}
	logFile = f
	queryLog.SetOutput(f)
}

func main() {
	hostsPath := flag.String("hosts", "/usr/local/etc/homelab/lan-dns.hosts", "覆盖表：每行 域名=IPv4")
	listen := flag.String("listen", ":53", "监听地址")
	up := flag.String("upstream", "1.1.1.1:53,8.8.8.8:53,9.9.9.9:53", "上游 DNS，逗号分隔，按顺序回退")
	logPath := flag.String("log", "", "查询日志路径，留空则写 stderr")
	flag.Parse()

	var err error
	records, err = loadRecords(*hostsPath)
	if err != nil {
		log.Fatalf("读取覆盖表失败: %v", err)
	}
	for _, s := range strings.Split(*up, ",") {
		s = strings.TrimSpace(s)
		if s == "" {
			continue
		}
		if !strings.Contains(s, ":") {
			s += ":53"
		}
		addr, err := net.ResolveUDPAddr("udp", s)
		if err != nil {
			log.Fatalf("上游地址无效 %q: %v", s, err)
		}
		upstreams = append(upstreams, addr)
	}
	if len(upstreams) == 0 {
		log.Fatal("没有可用的上游")
	}

	if *logPath != "" {
		f, err := os.OpenFile(*logPath, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0644)
		if err != nil {
			log.Fatalf("打开日志失败: %v", err)
		}
		logFile = f
		queryLog = log.New(f, "", log.LstdFlags|log.Lmsgprefix)
	} else {
		queryLog = log.New(os.Stderr, "", log.LstdFlags|log.Lmsgprefix)
	}

	pc, err := net.ListenPacket("udp", *listen)
	if err != nil {
		log.Fatalf("监听 %s 失败（53 端口可能被 Docker 占用，先取消容器的 53 发布）: %v", *listen, err)
	}
	queryLog.Printf("启动完成 监听=%s 覆盖=%d 条 上游=%v", *listen, len(records), up)

	buf := make([]byte, 4096)
	for {
		n, from, err := pc.ReadFrom(buf)
		if err != nil {
			queryLog.Printf("读包失败: %v", err)
			continue
		}
		pkt := make([]byte, n)
		copy(pkt, buf[:n])
		go handle(pc, pkt, from)
	}
}

var typeNames = map[uint16]string{
	1: "A", 2: "NS", 5: "CNAME", 6: "SOA", 12: "PTR",
	15: "MX", 16: "TXT", 28: "AAAA", 33: "SRV", 43: "DS",
	46: "RRSIG", 48: "DNSKEY", 65: "HTTPS", 257: "CAA",
}

func typeName(qtype uint16) string {
	if n, ok := typeNames[qtype]; ok {
		return n
	}
	return fmt.Sprintf("type%d", qtype)
}

func handle(pc net.PacketConn, pkt []byte, from net.Addr) {
	atomic.AddInt64(&qcount, 1)
	rotate()

	name, qtype, qnameEnd, ok := question(pkt)
	peer := from.String()
	if !ok {
		// 报文看不懂就原样丢给上游，别自己猜
		resp, upstream, err := forward(pkt, peer)
		if err != nil {
			queryLog.Printf("畸形报文 from %s 且上游全失败", peer)
			return
		}
		pc.WriteTo(resp, from)
		queryLog.Printf("(问题段无法解析) from %s -> %s", peer, upstream)
		return
	}

	if ip, hit := match(name); hit {
		var resp []byte
		if qtype == 1 {
			resp = answer(pkt, ip, qnameEnd)
		} else {
			resp = nodata(pkt, qnameEnd)
		}
		if _, err := pc.WriteTo(resp, from); err != nil {
			queryLog.Printf("回包失败 from %s: %v", peer, err)
			return
		}
		queryLog.Printf("query[%s] %s from %s -> 覆盖 %s", typeName(qtype), name, peer, ip)
		return
	}

	resp, upstream, err := forward(pkt, peer)
	if err != nil {
		queryLog.Printf("query[%s] %s from %s -> %v", typeName(qtype), name, peer, err)
		return
	}
	pc.WriteTo(resp, from)
	queryLog.Printf("query[%s] %s from %s -> %s", typeName(qtype), name, peer, upstream)
}

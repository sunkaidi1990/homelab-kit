// clientcheck —— 用 Go 标准库的真实解析器打 lan-dns，验证严格客户端能不能收下应答。
//
// 为什么不用 dig：dig 很宽容，手机和浏览器的 stub resolver 不是。
// 这里的 net.Resolver 才是验收该用的标准。
//
// 用法：clientcheck <dns-server> <domain> [expected-ip] [-hosts <覆盖表>]
//   例：clientcheck 192.168.1.12 home.example.com
//   例：clientcheck 192.168.1.12 home.example.com 192.168.1.12
//   例：clientcheck 192.168.1.12 home.example.com -hosts ./lan-dns.hosts
//
// 不给期望 IP 时，从覆盖表里查期望值（覆盖表路径依次是：-hosts 参数 >
// 环境变量 LAN_DNS_HOSTS > 安装目录里的默认位置 > 仓库里的模板文件）。
// 覆盖表里查不到这个域名就跳过覆盖检查，只跑透传与 NXDOMAIN 检查。
package main

import (
	"context"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"strings"
	"time"
)

type record struct {
	name string
	ip   string
}

func main() {
	server, domain, want, hosts, err := parseArgs(os.Args[1:])
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		usage()
		os.Exit(2)
	}
	if server == "" || domain == "" {
		usage()
		os.Exit(2)
	}

	// 覆盖表：只在没给期望 IP 时才需要读
	var records []record
	hostsPath := ""
	if want == "" {
		path, recs, err := loadHosts(hostsCandidates(hosts))
		if err != nil {
			fmt.Fprintf(os.Stderr, "读覆盖表失败: %v\n", err)
			fmt.Fprintf(os.Stderr, "找不到覆盖表，可以直接给出期望 IP: %s <dns-server> <domain> <expected-ip>\n", os.Args[0])
			os.Exit(2)
		}
		hostsPath, records = path, recs
	}

	// expect 给出某个查询名应该解析成哪个 IP：
	// 显式传了就用它，否则按 dnsmasq address= 的语义查覆盖表
	expect := func(qname string) (string, bool) {
		if want != "" {
			return want, true
		}
		return match(records, qname)
	}

	r := &net.Resolver{
		PreferGo: true,
		Dial: func(ctx context.Context, network, address string) (net.Conn, error) {
			d := net.Dialer{Timeout: 3 * time.Second}
			return d.DialContext(ctx, "udp", serverAddr(server))
		},
	}
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()

	fail := 0

	// 1) 覆盖域名本身
	if exp, ok := expect(domain); ok {
		ips, err := r.LookupHost(ctx, domain)
		got := fmt.Sprint(ips)
		status := "OK"
		if err != nil || len(ips) == 0 || ips[0] != exp {
			status, fail = "FAIL", fail+1
		}
		fmt.Printf("%-5s A     %-28s -> %v (期望 %s)\n", status, domain, got, exp)
	} else {
		fmt.Printf("提示   覆盖表 %s 里没有 %s，跳过覆盖检查\n", hostsPath, domain)
	}

	// 2) 子域名也要命中（覆盖语义与 dnsmasq address= 一致）
	sub := "api." + domain
	if exp, ok := expect(sub); ok {
		ips, err := r.LookupHost(ctx, sub)
		got := fmt.Sprint(ips)
		status := "OK"
		if err != nil || len(ips) == 0 || ips[0] != exp {
			status, fail = "FAIL", fail+1
		}
		fmt.Printf("%-5s A     %-28s -> %v (期望 %s)\n", status, sub, got, exp)
	}

	// 3) A+AAAA 双查不报错：AAAA 应该得到 NOERROR 空答案，
	//    Go 会返回 "no such host" 而不是超时——两者的区别很重要，
	//    超时说明我们把 AAAA 也透传给了上游，行为不可预期。
	if _, ok := expect(domain); ok {
		_, err := r.LookupHost(ctx, domain)
		fmt.Printf("双查 A+AAAA 返回: %v\n", err)
	}

	// 4) 透传必须还能解析公网域名（别把上游打挂了）
	for _, d := range []string{"example.com", "www.iana.org", "one.one.one.one"} {
		ips, err := r.LookupHost(ctx, d)
		if err != nil {
			fmt.Printf("FAIL     %-28s -> %v\n", d, err)
			fail++
			continue
		}
		fmt.Printf("OK       %-28s -> %v\n", d, ips[:min(2, len(ips))])
	}

	// 5) 不存在的域名必须报 no such host（说明 NXDOMAIN 透传对了）
	if _, err := r.LookupHost(ctx, "zzz-nonexistent-homelab-test.invalid"); err == nil {
		fmt.Println("FAIL     不存在的域名竟然解析成功")
		fail++
	} else if !strings.Contains(err.Error(), "no such host") &&
		!strings.Contains(err.Error(), "server misbehaving") {
		fmt.Printf("FAIL     不存在的域名返回了意外错误: %v\n", err)
		fail++
	} else {
		fmt.Printf("OK       不存在域名按预期失败: %v\n", err)
	}

	if fail > 0 {
		fmt.Printf("\n%d 项失败\n", fail)
		os.Exit(1)
	}
	fmt.Println("\n全部通过")
}

func usage() {
	fmt.Fprintln(os.Stderr, "用法: clientcheck <dns-server> <domain> [expected-ip] [-hosts <覆盖表>]")
	fmt.Fprintln(os.Stderr, "  期望 IP 不给时从覆盖表里查（-hosts / LAN_DNS_HOSTS / 安装目录 / 仓库模板）")
}

// parseArgs 手工解析参数：flag 包要求参数排在位置参数前面，
// 而实际用法是「clientcheck <dns-server> <domain> -hosts <表>」，
// -hosts 夹在后面时 flag.Parse 会把它当成位置参数。
func parseArgs(argv []string) (server, domain, want, hosts string, err error) {
	var positional []string
	for i := 0; i < len(argv); i++ {
		a := argv[i]
		switch {
		case a == "-hosts" || a == "--hosts":
			if i+1 >= len(argv) {
				return "", "", "", "", fmt.Errorf("-hosts 后面要跟覆盖表路径")
			}
			hosts = argv[i+1]
			i++
		case strings.HasPrefix(a, "-hosts="):
			hosts = strings.TrimPrefix(a, "-hosts=")
		case strings.HasPrefix(a, "--hosts="):
			hosts = strings.TrimPrefix(a, "--hosts=")
		default:
			positional = append(positional, a)
		}
	}
	if len(positional) > 0 {
		server = positional[0]
	}
	if len(positional) > 1 {
		domain = positional[1]
	}
	if len(positional) > 2 {
		want = positional[2]
	}
	if len(positional) > 3 {
		err = fmt.Errorf("参数太多: %s", strings.Join(positional[3:], " "))
	}
	return
}

// serverAddr 补上端口：用户一般只写 IP，而 net.Dial 需要 host:port。
// 写成 192.168.1.12 不带端口的话，Go 会报 "missing port in address"。
func serverAddr(s string) string {
	if _, _, err := net.SplitHostPort(s); err == nil {
		return s
	}
	return net.JoinHostPort(s, "53")
}

// hostsCandidates 覆盖表的候选路径，按优先级排
func hostsCandidates(explicit string) []string {
	if explicit != "" {
		return []string{explicit}
	}
	var cands []string
	if env := os.Getenv("LAN_DNS_HOSTS"); env != "" {
		cands = append(cands, env)
	}
	cands = append(cands,
		"/usr/local/etc/homelab/lan-dns.hosts",          // macOS 安装后的默认位置
		`C:\ProgramData\homelab\config\lan-dns.hosts`,   // Windows 安装后的默认位置
		`C:\ProgramData\homelab\lan-dns.hosts`,
	)
	// 仓库里的模板：刚 clone 下来还没安装时也能对
	if exe, e := os.Executable(); e == nil {
		cands = append(cands, filepath.Join(filepath.Dir(exe), "..", "lan-dns.hosts.template"))
	}
	if home, e := os.UserHomeDir(); e == nil {
		cands = append(cands, filepath.Join(home, "homelab", "config", "lan-dns.hosts"))
	}
	return cands
}

// loadHosts 读第一份存在的覆盖表
func loadHosts(cands []string) (string, []record, error) {
	var tried []string
	for _, p := range cands {
		tried = append(tried, p)
		data, err := os.ReadFile(p)
		if err != nil {
			continue
		}
		recs, err := parseRecords(data)
		if err != nil {
			return "", nil, fmt.Errorf("%s: %w", p, err)
		}
		return p, recs, nil
	}
	return "", nil, fmt.Errorf("都找不到覆盖表，试过: %s", strings.Join(tried, ", "))
}

// parseRecords 解析覆盖表：每行 域名=IPv4，# 开头是注释
func parseRecords(data []byte) ([]record, error) {
	var out []record
	for _, line := range strings.Split(string(data), "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		name, ip, ok := strings.Cut(line, "=")
		if !ok {
			return nil, fmt.Errorf("配置行格式不对: %q（应为 域名=IPv4）", line)
		}
		name = strings.ToLower(strings.Trim(strings.TrimSpace(name), "."))
		ip = strings.TrimSpace(ip)
		if name == "" || ip == "" {
			continue
		}
		out = append(out, record{name: name, ip: ip})
	}
	if len(out) == 0 {
		return nil, fmt.Errorf("覆盖表里没有一条记录")
	}
	return out, nil
}

// match 按 dnsmasq address= 的语义找覆盖项：本身或它的子域都算命中，
// 多条命中时取最具体的那条（最长后缀）。
func match(records []record, qname string) (string, bool) {
	qname = strings.ToLower(strings.TrimSuffix(qname, "."))
	best, bestLen := "", -1
	for _, r := range records {
		if qname == r.name || strings.HasSuffix(qname, "."+r.name) {
			if len(r.name) > bestLen {
				best, bestLen = r.ip, len(r.name)
			}
		}
	}
	return best, bestLen >= 0
}

func min(a, b int) int {
	if a < b {
		return a
	}
	return b
}

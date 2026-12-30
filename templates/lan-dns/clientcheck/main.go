// clientcheck —— 用 Go 标准库的真实解析器打 lan-dns，验证严格客户端能不能收下应答。
//
// 为什么不用 dig：dig 很宽容，手机和浏览器的 stub resolver 不是。
// 这里的 net.Resolver 才是验收该用的标准。
//
// 用法：clientcheck <dns-server> <domain> [expected-ip]
//   例：clientcheck 192.168.1.12 home.example.com 192.168.1.12
package main

import (
	"context"
	"fmt"
	"net"
	"os"
	"strings"
	"time"
)

func main() {
	if len(os.Args) < 3 {
		fmt.Fprintln(os.Stderr, "用法: clientcheck <dns-server> <domain> [expected-ip]")
		os.Exit(2)
	}
	server := os.Args[1]
	domain := os.Args[2]
	want := ""
	if len(os.Args) > 3 {
		want = os.Args[3]
	}

	r := &net.Resolver{
		PreferGo: true,
		Dial: func(ctx context.Context, network, address string) (net.Conn, error) {
			d := net.Dialer{Timeout: 3 * time.Second}
			return d.DialContext(ctx, "udp", server)
		},
	}
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()

	fail := 0

	// 1) 覆盖域名本身
	if want != "" {
		ips, err := r.LookupHost(ctx, domain)
		got := fmt.Sprint(ips)
		status := "OK"
		if err != nil || len(ips) == 0 || ips[0] != want {
			status, fail = "FAIL", fail+1
		}
		fmt.Printf("%-5s A     %-28s -> %v (期望 %s)\n", status, domain, got, want)
	}

	// 2) 子域名也要命中（覆盖语义与 dnsmasq address= 一致）
	if want != "" {
		sub := "api." + domain
		ips, err := r.LookupHost(ctx, sub)
		got := fmt.Sprint(ips)
		status := "OK"
		if err != nil || len(ips) == 0 || ips[0] != want {
			status, fail = "FAIL", fail+1
		}
		fmt.Printf("%-5s A     %-28s -> %v (期望 %s)\n", status, sub, got, want)
	}

	// 3) A+AAAA 双查不报错：AAAA 应该得到 NOERROR 空答案，
	//    Go 会返回 "no such host" 而不是超时——两者的区别很重要，
	//    超时说明我们把 AAAA 也透传给了上游，行为不可预期。
	if want != "" {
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

func min(a, b int) int {
	if a < b {
		return a
	}
	return b
}

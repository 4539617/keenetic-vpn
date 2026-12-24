// vpn-panel — минимальная веб-панель управления VPN на роутере (Entware).
//
// Слушает только LAN-адрес роутера, управляет теми же файлами и скриптами, что и
// install.sh: S95vpn (старт/стоп), policy-request.json + policy-watcher.sh (режим).
package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"syscall"
	"time"
)

const (
	stateDir    = "/opt/etc/vpn-state"
	initScript  = "/opt/etc/init.d/S95vpn"
	corePIDFile = "/var/run/vpn-core.pid"
	coreLog     = "/var/log/vpn-core.log"
	tunIface    = "vpntun0"
)

type status struct {
	Running  bool     `json:"running"` // процесс vpn-core жив
	TunIP    string   `json:"tun_ip"`  // адрес на vpntun0 (пусто = туннель не поднят)
	Mode     string   `json:"mode"`    // применённый режим
	Pending  bool     `json:"pending"` // запрос режима ещё не применён
	Peer     string   `json:"peer"`
	Prefixes []string `json:"prefixes"`
	Log      []string `json:"log"`
}

func main() {
	listen := flag.String("listen", "127.0.0.1:18443", "адрес и порт панели (LAN-адрес роутера)")
	check := flag.Bool("check", false, "напечатать 'vpn-panel ok' и выйти (проверка бинаря установщиком)")
	flag.Parse()
	if *check {
		fmt.Println("vpn-panel ok")
		return
	}

	mux := http.NewServeMux()
	mux.HandleFunc("/", handleIndex)
	mux.HandleFunc("/api/status", handleStatus)
	mux.HandleFunc("/api/vpn", guarded(handleVPN))
	mux.HandleFunc("/api/mode", guarded(handleMode))

	log.Printf("vpn-panel: listening on %s", *listen)
	srv := &http.Server{Addr: *listen, Handler: mux, ReadHeaderTimeout: 10 * time.Second}
	log.Fatal(srv.ListenAndServe())
}

// guarded пропускает только POST с заголовком X-Panel. Чужая страница в браузере
// не может добавить такой заголовок без CORS-preflight, на который мы не отвечаем:
// это защита от запросов к панели с посторонних сайтов (CSRF).
func guarded(h http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost || r.Header.Get("X-Panel") != "1" {
			http.Error(w, "forbidden", http.StatusForbidden)
			return
		}
		h(w, r)
	}
}

func handleIndex(w http.ResponseWriter, r *http.Request) {
	if r.URL.Path != "/" {
		http.NotFound(w, r)
		return
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	io.WriteString(w, indexHTML)
}

func handleStatus(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, collectStatus())
}

func handleVPN(w http.ResponseWriter, r *http.Request) {
	var req struct {
		On bool `json:"on"`
	}
	if err := json.NewDecoder(io.LimitReader(r.Body, 1024)).Decode(&req); err != nil {
		http.Error(w, "bad json", http.StatusBadRequest)
		return
	}
	action := "stop"
	if req.On {
		action = "start"
	}
	if err := runDetached(initScript, action); err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	writeJSON(w, http.StatusAccepted, map[string]string{"status": "accepted", "action": action})
}

func handleMode(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Mode     string   `json:"mode"`
		Prefixes []string `json:"prefixes"`
	}
	if err := json.NewDecoder(io.LimitReader(r.Body, 64*1024)).Decode(&req); err != nil {
		http.Error(w, "bad json", http.StatusBadRequest)
		return
	}
	if err := applyMode(req.Mode, req.Prefixes); err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}
	writeJSON(w, http.StatusOK, collectStatus())
}

// applyMode пишет policy-request.json в формате, который разбирает policy-watcher.sh
// (он читает поля grep-ом, поэтому JSON должен быть компактным), и сразу запускает
// watcher: supervisor вызывает его только пока VPN включён.
func applyMode(mode string, prefixes []string) error {
	switch mode {
	case "off", "white", "black":
	default:
		return fmt.Errorf("неизвестный режим %q", mode)
	}
	clean := []string{}
	for _, p := range prefixes {
		p = strings.TrimSpace(p)
		if p == "" {
			continue
		}
		if strings.Contains(p, "/") {
			ip, _, err := net.ParseCIDR(p)
			if err != nil || ip.To4() == nil {
				return fmt.Errorf("не IPv4-префикс: %q", p)
			}
		} else if ip := net.ParseIP(p); ip == nil || ip.To4() == nil {
			return fmt.Errorf("не IPv4-адрес: %q", p)
		}
		clean = append(clean, p)
	}
	pj, _ := json.Marshal(clean)
	body := fmt.Sprintf(`{"schema":1,"request_id":"panel-%d","mode":"%s","prefixes":%s,"domains":[],"wildcards":[]}`+"\n",
		time.Now().Unix(), mode, pj)

	tmp := stateDir + "/policy-request.json.tmp"
	if err := os.WriteFile(tmp, []byte(body), 0o644); err != nil {
		return err
	}
	if err := os.Rename(tmp, stateDir+"/policy-request.json"); err != nil {
		return err
	}
	if out, err := exec.Command(stateDir + "/policy-watcher.sh").CombinedOutput(); err != nil {
		return fmt.Errorf("policy-watcher: %v: %s", err, strings.TrimSpace(string(out)))
	}
	return nil
}

// runDetached запускает команду в отдельной сессии и не ждёт её: init-скрипт
// оставляет supervisor в фоне, он не должен зависеть от процесса панели.
func runDetached(name string, args ...string) error {
	cmd := exec.Command(name, args...)
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	if err := cmd.Start(); err != nil {
		return err
	}
	go cmd.Wait()
	return nil
}

func collectStatus() status {
	s := status{Prefixes: []string{}, Log: []string{}}

	if b, err := os.ReadFile(corePIDFile); err == nil {
		if pid, err := strconv.Atoi(strings.TrimSpace(string(b))); err == nil && pid > 0 {
			s.Running = syscall.Kill(pid, 0) == nil
		}
	}
	if ifc, err := net.InterfaceByName(tunIface); err == nil {
		if addrs, err := ifc.Addrs(); err == nil {
			for _, a := range addrs {
				if ipn, ok := a.(*net.IPNet); ok && ipn.IP.To4() != nil {
					s.TunIP = ipn.IP.String()
					break
				}
			}
		}
	}
	if b, err := os.ReadFile(stateDir + "/peer"); err == nil {
		s.Peer = strings.TrimSpace(string(b))
	}

	var st struct {
		Mode string `json:"mode"`
		Last string `json:"last"`
	}
	readJSON(stateDir+"/policy-host-status.json", &st)
	var rq struct {
		RequestID string   `json:"request_id"`
		Prefixes  []string `json:"prefixes"`
	}
	readJSON(stateDir+"/policy-request.json", &rq)
	s.Mode = st.Mode
	s.Pending = rq.RequestID != "" && rq.RequestID != st.Last
	if rq.Prefixes != nil {
		s.Prefixes = rq.Prefixes
	}

	s.Log = tailLines(coreLog, 15)
	return s
}

func readJSON(path string, v any) {
	if b, err := os.ReadFile(path); err == nil {
		_ = json.Unmarshal(b, v)
	}
}

// tailLines читает последние n строк, не загружая весь файл (лог лежит в RAM).
func tailLines(path string, n int) []string {
	f, err := os.Open(path)
	if err != nil {
		return []string{}
	}
	defer f.Close()
	fi, err := f.Stat()
	if err != nil {
		return []string{}
	}
	const window = 8192
	off := fi.Size() - window
	if off < 0 {
		off = 0
	}
	buf := make([]byte, fi.Size()-off)
	if _, err := f.ReadAt(buf, off); err != nil && err != io.EOF {
		return []string{}
	}
	lines := strings.Split(strings.TrimRight(string(buf), "\n"), "\n")
	if off > 0 && len(lines) > 0 {
		lines = lines[1:] // первая строка окна может быть обрезана
	}
	if len(lines) > n {
		lines = lines[len(lines)-n:]
	}
	return lines
}

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(v)
}

const indexHTML = `<!DOCTYPE html>
<html lang="ru"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Meridian VPN</title>
<style>
body{font:15px/1.5 system-ui,sans-serif;max-width:640px;margin:20px auto;padding:0 12px;color:#1f2328}
h1{font-size:20px} .card{border:1px solid #e5e7eb;border-radius:8px;padding:12px 14px;margin:12px 0;background:#f7f8fa}
button{font:inherit;padding:7px 14px;margin:2px;border:1px solid #c9ced6;border-radius:6px;background:#fff;cursor:pointer}
button.on{background:#3b82d4;color:#fff;border-color:#3b82d4} button:disabled{opacity:.5}
textarea{width:100%;box-sizing:border-box;font:13px monospace} pre{font-size:12px;white-space:pre-wrap;word-break:break-all;margin:0}
.ok{color:#1a7f37} .bad{color:#cf222e} .muted{color:#57606a;font-size:13px}
</style></head><body>
<h1>Meridian VPN</h1>
<div class="card">
 <div>Процесс: <b id="running">…</b> &nbsp; Туннель: <b id="tun">…</b></div>
 <div class="muted">Сервер: <span id="peer">…</span></div>
 <div style="margin-top:8px"><button id="bon">Включить VPN</button><button id="boff">Выключить VPN</button></div>
</div>
<div class="card">
 <div>Режим маршрутизации: <b id="mode">…</b> <span id="pending" class="muted"></span></div>
 <div class="muted">off — напрямую; white — весь LAN через VPN; black — через VPN только адреса из списка</div>
 <div style="margin-top:8px">
  <button data-m="off">off</button><button data-m="white">white</button><button data-m="black">black</button>
 </div>
 <div style="margin-top:8px"><div class="muted">Адреса для black (IPv4 или подсеть, по одному в строке):</div>
 <textarea id="prefixes" rows="4" placeholder="1.2.3.4&#10;5.6.0.0/16"></textarea></div>
</div>
<div class="card"><div class="muted">Лог vpn-core</div><pre id="log"></pre></div>
<div id="msg" class="bad"></div>
<script>
function $(i){return document.getElementById(i)}
function post(url,body){return fetch(url,{method:"POST",headers:{"X-Panel":"1","Content-Type":"application/json"},body:JSON.stringify(body)}).then(function(r){return r.text().then(function(t){if(!r.ok)throw new Error(t||r.status);return t})})}
var edited=false; $("prefixes").addEventListener("input",function(){edited=true});
function render(s){
 $("running").textContent=s.running?"запущен":"остановлен"; $("running").className=s.running?"ok":"bad";
 $("tun").textContent=s.tun_ip?("подключён ("+s.tun_ip+")"):"нет соединения"; $("tun").className=s.tun_ip?"ok":"bad";
 $("peer").textContent=s.peer||"—"; $("mode").textContent=s.mode||"—";
 $("pending").textContent=s.pending?"(применяется…)":"";
 var b=document.querySelectorAll("[data-m]"); for(var i=0;i<b.length;i++){b[i].className=(b[i].getAttribute("data-m")===s.mode)?"on":""}
 if(!edited)$("prefixes").value=(s.prefixes||[]).join("\n");
 $("log").textContent=(s.log||[]).join("\n");
}
function refresh(){fetch("/api/status").then(function(r){return r.json()}).then(render).catch(function(e){$("msg").textContent="Нет связи с панелью"})}
function act(p){$("msg").textContent="";p.then(function(){edited=false;setTimeout(refresh,800)}).catch(function(e){$("msg").textContent=e.message})}
$("bon").onclick=function(){act(post("/api/vpn",{on:true}))};
$("boff").onclick=function(){act(post("/api/vpn",{on:false}))};
var mb=document.querySelectorAll("[data-m]");
for(var i=0;i<mb.length;i++){mb[i].onclick=function(){
 var m=this.getAttribute("data-m");
 act(post("/api/mode",{mode:m,prefixes:$("prefixes").value.split("\n")}))}}
refresh(); setInterval(refresh,3000);
</script></body></html>
`

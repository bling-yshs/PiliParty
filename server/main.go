// PiliParty 一起看中转服务。
//
// 服务端只负责房间管理与消息转发：房主上报播放状态，服务端打上时间戳后广播给成员，
// 是否校准由成员端自行判断。所有状态仅保存在内存中，重启即清空。
package main

import (
	"log"
	"net/http"
	"os"
	"strconv"
	"time"

	"github.com/gorilla/websocket"
)

type config struct {
	addr         string
	maxRooms     int
	maxMembers   int
	maxMsgPerSec int
	hostGrace    time.Duration
}

func envInt(key string, def int) int {
	if v := os.Getenv(key); v != "" {
		if n, err := strconv.Atoi(v); err == nil && n > 0 {
			return n
		}
		log.Printf("环境变量 %s=%q 无效，使用默认值 %d", key, v, def)
	}
	return def
}

func loadConfig() config {
	port := os.Getenv("PORT")
	if port == "" {
		port = "8080"
	}
	return config{
		addr:         ":" + port,
		maxRooms:     envInt("MAX_ROOMS", 1000),
		maxMembers:   envInt("MAX_MEMBERS", 20),
		maxMsgPerSec: envInt("MAX_MSG_PER_SEC", 20),
		hostGrace:    time.Duration(envInt("HOST_GRACE_SECONDS", 30)) * time.Second,
	}
}

var upgrader = websocket.Upgrader{
	ReadBufferSize:  4096,
	WriteBufferSize: 4096,
	// 客户端是 App 而非浏览器页面，不做 Origin 校验
	CheckOrigin: func(*http.Request) bool { return true },
}

func main() {
	cfg := loadConfig()
	hub := newHub(cfg)

	mux := http.NewServeMux()
	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/" {
			http.NotFound(w, r)
			return
		}
		_, _ = w.Write([]byte("PiliParty watch-together server\n"))
	})
	mux.HandleFunc("/health", func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte("ok\n"))
	})
	mux.HandleFunc("/ws", func(w http.ResponseWriter, r *http.Request) {
		conn, err := upgrader.Upgrade(w, r, nil)
		if err != nil {
			return
		}
		hub.serve(conn)
	})

	log.Printf(
		"listening on %s (maxRooms=%d, maxMembers=%d, maxMsgPerSec=%d, hostGrace=%s)",
		cfg.addr, cfg.maxRooms, cfg.maxMembers, cfg.maxMsgPerSec, cfg.hostGrace,
	)
	srv := &http.Server{
		Addr:              cfg.addr,
		Handler:           mux,
		ReadHeaderTimeout: 10 * time.Second,
	}
	log.Fatal(srv.ListenAndServe())
}

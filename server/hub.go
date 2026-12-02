package main

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"log"
	"regexp"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/gorilla/websocket"
)

const (
	roleHost   = "host"
	roleMember = "member"

	statusFollowing = "following"
	statusAway      = "away"
	statusBuffering = "buffering"

	writeWait    = 10 * time.Second
	pongWait     = 60 * time.Second
	pingInterval = 25 * time.Second
	maxMsgSize   = 8 * 1024
	sendBuffer   = 64

	// 成员请求房主观看自己当前视频的冷却时间
	requestCooldown = 10 * time.Second

	maxPlaylistItems = 50
)

var roomIDPattern = regexp.MustCompile(`^[A-Za-z0-9]{1,6}$`)

// VideoState 房主上报的播放状态。At 由服务端在收到时写入（毫秒时间戳），
// 成员端用「当前服务器时间 - At」乘以倍速推算房主此刻的进度。
type VideoState struct {
	Bvid     string  `json:"bvid"`
	Cid      int64   `json:"cid"`
	Title    string  `json:"title"`
	Position int64   `json:"position"`
	Duration int64   `json:"duration"`
	Speed    float64 `json:"speed"`
	Paused   bool    `json:"paused"`
	At       int64   `json:"at"`
}

type inMessage struct {
	Type     string      `json:"type"`
	Room     string      `json:"room"`
	Password string      `json:"password"`
	ClientID string      `json:"clientId"`
	Name     string      `json:"name"`
	Face     string      `json:"face"`
	State    *VideoState `json:"state"`
	Status   string      `json:"status"`
	T        int64       `json:"t"`
	// Auto 标记邀请是否由房主换视频自动触发（成员端据此决定跟随者是否倒计时自动跟随）
	Auto bool `json:"auto"`
	// ID 播放列表项 ID（playlistRemove 使用）
	ID string `json:"id"`
}

// playlistItem 房间共享的待看列表项。addedByClientID 用于判断归属（重连后仍能删除自己加的），
// 不下发；下发时按接收者计算 mine。
type playlistItem struct {
	id              string
	bvid            string
	cid             int64
	title           string
	duration        int64
	addedByName     string
	addedByClientID string
}

type memberInfo struct {
	ID     string `json:"id"`
	Name   string `json:"name"`
	Face   string `json:"face"`
	Role   string `json:"role"`
	Status string `json:"status"`
}

type client struct {
	conn *websocket.Conn
	send chan []byte

	// publicID 用于成员列表展示；clientID 是客户端持久化的身份凭证，
	// 只用于断线后找回房主位，绝不下发给其他人
	publicID string
	clientID string
	name     string
	face     string
	role     string
	status   string

	room   *room
	closed bool

	lastRequest time.Time

	// 令牌桶限流
	tokens     float64
	lastRefill time.Time
}

type room struct {
	id       string
	password string
	clients  map[*client]struct{}
	host     *client

	// 房主断线后保留房主位：在宽限期内，同一 clientID 重新加入仍是房主
	reservedHostID string
	reserveTimer   *time.Timer

	state *VideoState

	playlist []*playlistItem
}

type hub struct {
	cfg   config
	mu    sync.Mutex
	rooms map[string]*room
}

func newHub(cfg config) *hub {
	return &hub{cfg: cfg, rooms: make(map[string]*room)}
}

func nowMillis() int64 { return time.Now().UnixMilli() }

func randomID() string {
	b := make([]byte, 8)
	_, _ = rand.Read(b)
	return hex.EncodeToString(b)
}

func truncate(s string, max int) string {
	if utf8.RuneCountInString(s) <= max {
		return s
	}
	return string([]rune(s)[:max])
}

func (h *hub) serve(conn *websocket.Conn) {
	c := &client{
		conn:       conn,
		send:       make(chan []byte, sendBuffer),
		publicID:   randomID(),
		status:     statusAway,
		tokens:     float64(h.cfg.maxMsgPerSec) * 2,
		lastRefill: time.Now(),
	}
	go c.writeLoop()
	h.readLoop(c)
}

func (c *client) writeLoop() {
	ticker := time.NewTicker(pingInterval)
	defer func() {
		ticker.Stop()
		_ = c.conn.Close()
	}()
	for {
		select {
		case msg, ok := <-c.send:
			_ = c.conn.SetWriteDeadline(time.Now().Add(writeWait))
			if !ok {
				_ = c.conn.WriteMessage(websocket.CloseMessage, []byte{})
				return
			}
			if err := c.conn.WriteMessage(websocket.TextMessage, msg); err != nil {
				return
			}
		case <-ticker.C:
			_ = c.conn.SetWriteDeadline(time.Now().Add(writeWait))
			if err := c.conn.WriteMessage(websocket.PingMessage, nil); err != nil {
				return
			}
		}
	}
}

func (h *hub) readLoop(c *client) {
	defer h.disconnect(c)
	c.conn.SetReadLimit(maxMsgSize)
	_ = c.conn.SetReadDeadline(time.Now().Add(pongWait))
	c.conn.SetPongHandler(func(string) error {
		return c.conn.SetReadDeadline(time.Now().Add(pongWait))
	})
	for {
		_, data, err := c.conn.ReadMessage()
		if err != nil {
			return
		}
		_ = c.conn.SetReadDeadline(time.Now().Add(pongWait))
		if !h.allow(c) {
			h.mu.Lock()
			h.sendError(c, "rate_limited", "消息过于频繁")
			h.closeClient(c)
			h.mu.Unlock()
			return
		}
		var msg inMessage
		if err := json.Unmarshal(data, &msg); err != nil {
			h.mu.Lock()
			h.sendError(c, "bad_request", "消息格式错误")
			h.mu.Unlock()
			continue
		}
		if !h.handle(c, &msg) {
			return
		}
	}
}

// allow 令牌桶限流，桶容量为每秒上限的 2 倍。
func (h *hub) allow(c *client) bool {
	now := time.Now()
	rate := float64(h.cfg.maxMsgPerSec)
	c.tokens += now.Sub(c.lastRefill).Seconds() * rate
	if c.tokens > rate*2 {
		c.tokens = rate * 2
	}
	c.lastRefill = now
	if c.tokens < 1 {
		return false
	}
	c.tokens--
	return true
}

// handle 处理一条消息，返回 false 表示连接应结束。
func (h *hub) handle(c *client, msg *inMessage) bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	if c.closed {
		return false
	}

	switch msg.Type {
	case "ping":
		h.sendJSON(c, map[string]any{"type": "pong", "t": msg.T, "serverTime": nowMillis()})
	case "join":
		h.join(c, msg)
	case "leave":
		if c.room != nil {
			h.removeFromRoom(c, false)
		}
		h.closeClient(c)
		return false
	case "state":
		if c.room != nil && c.room.host == c {
			h.updateState(c.room, msg.State)
		}
	case "invite":
		if r := c.room; r != nil && r.host == c && r.state != nil {
			h.broadcast(r, c, map[string]any{"type": "invite", "state": r.state, "auto": msg.Auto})
		}
	case "request":
		h.request(c, msg.State)
	case "playlistAdd":
		h.playlistAdd(c, msg.State)
	case "playlistRemove":
		h.playlistRemove(c, msg.ID)
	case "status":
		if c.room != nil {
			switch msg.Status {
			case statusFollowing, statusAway, statusBuffering:
				if c.status != msg.Status {
					c.status = msg.Status
					h.broadcastMembers(c.room)
				}
			}
		}
	default:
		h.sendError(c, "bad_request", "未知的消息类型")
	}
	return true
}

func (h *hub) join(c *client, msg *inMessage) {
	if c.room != nil {
		h.sendError(c, "bad_request", "已在房间中")
		return
	}
	if !roomIDPattern.MatchString(msg.Room) {
		h.sendError(c, "bad_room", "房间号只能是 1-6 位英文或数字")
		return
	}
	if msg.ClientID == "" || len(msg.ClientID) > 64 {
		h.sendError(c, "bad_request", "缺少客户端标识")
		return
	}
	password := truncate(msg.Password, 32)

	r := h.rooms[msg.Room]
	if r == nil {
		if len(h.rooms) >= h.cfg.maxRooms {
			h.sendError(c, "server_full", "服务器房间数已达上限")
			return
		}
		r = &room{id: msg.Room, password: password, clients: make(map[*client]struct{})}
		h.rooms[r.id] = r
		log.Printf("room %s created (rooms=%d)", r.id, len(h.rooms))
	} else if r.password != password {
		h.sendError(c, "wrong_password", "房间密码错误")
		return
	}

	// 同一客户端的旧连接（例如断线后服务端还没察觉）直接顶掉，并继承它的身份
	var stale *client
	for other := range r.clients {
		if other.clientID == msg.ClientID {
			stale = other
			break
		}
	}
	if stale == nil && len(r.clients) >= h.cfg.maxMembers {
		h.sendError(c, "room_full", "房间人数已满")
		return
	}

	c.clientID = msg.ClientID
	c.name = truncate(msg.Name, 40)
	if c.name == "" {
		c.name = "游客"
	}
	c.face = truncate(msg.Face, 512)
	c.status = statusAway

	switch {
	case stale != nil && r.host == stale:
		h.dropStale(r, stale)
		r.host = c
		c.role = roleHost
	case stale != nil:
		h.dropStale(r, stale)
		c.role = roleMember
	case r.host == nil && (r.reservedHostID == "" || r.reservedHostID == c.clientID):
		reclaim := r.reservedHostID == c.clientID
		h.cancelReservation(r)
		if !reclaim {
			// 新房主还没有上报，旧状态作废
			r.state = nil
		}
		r.host = c
		c.role = roleHost
	default:
		c.role = roleMember
	}

	c.room = r
	r.clients[c] = struct{}{}

	h.sendJSON(c, map[string]any{
		"type":       "joined",
		"room":       r.id,
		"role":       c.role,
		"selfId":     c.publicID,
		"state":      r.state,
		"members":    h.memberList(r),
		"hostAway":   h.hostAway(r),
		"playlist":   h.playlistFor(r, c),
		"serverTime": nowMillis(),
	})
	h.broadcastMembers(r)
}

func (h *hub) playlistAdd(c *client, s *VideoState) {
	r := c.room
	if r == nil {
		return
	}
	if !sanitizeState(s) {
		h.sendError(c, "bad_request", "视频信息无效")
		return
	}
	for _, item := range r.playlist {
		if item.bvid == s.Bvid && item.cid == s.Cid {
			h.sendError(c, "playlist_duplicate", "该视频已在播放列表中")
			return
		}
	}
	if len(r.playlist) >= maxPlaylistItems {
		h.sendError(c, "playlist_full", "播放列表已满")
		return
	}
	r.playlist = append(r.playlist, &playlistItem{
		id:              randomID(),
		bvid:            s.Bvid,
		cid:             s.Cid,
		title:           s.Title,
		duration:        s.Duration,
		addedByName:     c.name,
		addedByClientID: c.clientID,
	})
	h.sendJSON(c, map[string]any{"type": "playlistAdded"})
	h.broadcastPlaylist(r)
}

// playlistRemove 房主可删除任意项，成员只能删除自己添加的。房主从列表播放时也走这里移除。
func (h *hub) playlistRemove(c *client, id string) {
	r := c.room
	if r == nil {
		return
	}
	for i, item := range r.playlist {
		if item.id != id {
			continue
		}
		if r.host != c && item.addedByClientID != c.clientID {
			h.sendError(c, "forbidden", "只能删除自己添加的视频")
			return
		}
		r.playlist = append(r.playlist[:i], r.playlist[i+1:]...)
		h.broadcastPlaylist(r)
		return
	}
}

func (h *hub) playlistFor(r *room, c *client) []map[string]any {
	list := make([]map[string]any, 0, len(r.playlist))
	for _, item := range r.playlist {
		list = append(list, map[string]any{
			"id":       item.id,
			"bvid":     item.bvid,
			"cid":      item.cid,
			"title":    item.title,
			"duration": item.duration,
			"addedBy":  item.addedByName,
			"mine":     item.addedByClientID == c.clientID,
		})
	}
	return list
}

// broadcastPlaylist 按接收者单独下发，以便计算每一项的 mine。
func (h *hub) broadcastPlaylist(r *room) {
	for c := range r.clients {
		h.sendJSON(c, map[string]any{"type": "playlist", "playlist": h.playlistFor(r, c)})
	}
}

func (h *hub) dropStale(r *room, stale *client) {
	delete(r.clients, stale)
	stale.room = nil
	h.closeClient(stale)
}

// sanitizeState 校验并规范化客户端上报的播放状态，写入服务端时间戳。无效时返回 false。
func sanitizeState(s *VideoState) bool {
	if s == nil || s.Bvid == "" || len(s.Bvid) > 20 || s.Cid <= 0 {
		return false
	}
	if s.Speed <= 0 || s.Speed > 16 {
		s.Speed = 1
	}
	if s.Position < 0 {
		s.Position = 0
	}
	s.Title = truncate(s.Title, 200)
	s.At = nowMillis()
	return true
}

func (h *hub) updateState(r *room, s *VideoState) {
	if s != nil && !sanitizeState(s) {
		return
	}
	r.state = s
	h.broadcast(r, r.host, map[string]any{"type": "state", "state": s})
}

// request 成员请求房主观看自己当前的视频（含进度），只转发给房主。
func (h *hub) request(c *client, s *VideoState) {
	r := c.room
	if r == nil || r.host == c {
		return
	}
	if r.host == nil {
		h.sendError(c, "no_host", "房间暂无房主")
		return
	}
	if !sanitizeState(s) {
		h.sendError(c, "bad_request", "视频信息无效")
		return
	}
	if wait := requestCooldown - time.Since(c.lastRequest); wait > 0 {
		h.sendError(c, "request_cooldown", "请求过于频繁，请稍后再试")
		return
	}
	c.lastRequest = time.Now()
	h.sendJSON(r.host, map[string]any{"type": "request", "from": h.info(c), "state": s})
	h.sendJSON(c, map[string]any{"type": "requestSent"})
}

func (h *hub) cancelReservation(r *room) {
	if r.reserveTimer != nil {
		r.reserveTimer.Stop()
		r.reserveTimer = nil
	}
	r.reservedHostID = ""
}

// removeFromRoom 把客户端移出房间。keepHostSeat 为 true 时（房主意外断线）保留房主位。
func (h *hub) removeFromRoom(c *client, keepHostSeat bool) {
	r := c.room
	if r == nil {
		return
	}
	delete(r.clients, c)
	c.room = nil

	if r.host == c {
		r.host = nil
		if keepHostSeat {
			r.reservedHostID = c.clientID
			clientID := c.clientID
			r.reserveTimer = time.AfterFunc(h.cfg.hostGrace, func() {
				h.mu.Lock()
				defer h.mu.Unlock()
				if h.rooms[r.id] != r || r.reservedHostID != clientID || r.host != nil {
					return
				}
				r.reserveTimer = nil
				r.reservedHostID = ""
				r.state = nil
				h.broadcast(r, nil, map[string]any{"type": "state", "state": nil})
				h.broadcastMembers(r)
				h.maybeDestroy(r)
			})
		} else {
			r.state = nil
			h.broadcast(r, nil, map[string]any{"type": "state", "state": nil})
		}
	}
	h.broadcastMembers(r)
	h.maybeDestroy(r)
}

func (h *hub) maybeDestroy(r *room) {
	if len(r.clients) == 0 && r.reservedHostID == "" && h.rooms[r.id] == r {
		delete(h.rooms, r.id)
		log.Printf("room %s destroyed (rooms=%d)", r.id, len(h.rooms))
	}
}

func (h *hub) disconnect(c *client) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if c.room != nil {
		h.removeFromRoom(c, true)
	}
	h.closeClient(c)
}

func (h *hub) hostAway(r *room) bool {
	return r.host == nil && r.reservedHostID != ""
}

func (h *hub) memberList(r *room) []memberInfo {
	list := make([]memberInfo, 0, len(r.clients))
	if r.host != nil {
		list = append(list, h.info(r.host))
	}
	for c := range r.clients {
		if c != r.host {
			list = append(list, h.info(c))
		}
	}
	return list
}

func (h *hub) info(c *client) memberInfo {
	return memberInfo{ID: c.publicID, Name: c.name, Face: c.face, Role: c.role, Status: c.status}
}

func (h *hub) broadcastMembers(r *room) {
	h.broadcast(r, nil, map[string]any{
		"type":     "members",
		"members":  h.memberList(r),
		"hostAway": h.hostAway(r),
	})
}

func (h *hub) broadcast(r *room, except *client, v any) {
	data, err := json.Marshal(v)
	if err != nil {
		return
	}
	for c := range r.clients {
		if c != except {
			h.sendRaw(c, data)
		}
	}
}

func (h *hub) sendJSON(c *client, v any) {
	data, err := json.Marshal(v)
	if err != nil {
		return
	}
	h.sendRaw(c, data)
}

func (h *hub) sendError(c *client, code, message string) {
	h.sendJSON(c, map[string]any{"type": "error", "code": code, "message": message})
}

// sendRaw 非阻塞发送；对端消费过慢导致缓冲区满时直接断开它。调用方须持有 h.mu。
func (h *hub) sendRaw(c *client, data []byte) {
	if c.closed {
		return
	}
	select {
	case c.send <- data:
	default:
		if c.room != nil {
			h.removeFromRoom(c, true)
		}
		h.closeClient(c)
	}
}

// closeClient 关闭发送通道，写协程随后关闭连接，读协程因读失败退出。调用方须持有 h.mu。
func (h *hub) closeClient(c *client) {
	if c.closed {
		return
	}
	c.closed = true
	close(c.send)
}

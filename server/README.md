# PiliParty 一起看服务端

PiliParty「一起看」功能的 WebSocket 中转服务。服务端只做房间管理和消息转发，不保存任何数据（状态全在内存中，重启即清空），任何人都可以自行部署。

## 部署

```bash
docker run -d --name piliparty-server --restart unless-stopped \
  -p 8080:8080 \
  ghcr.io/bling-yshs/piliparty-server:latest
```

服务端本身只提供明文 `ws://`。公网部署建议放在 Nginx / Caddy 等反向代理之后提供 `wss://`，例如 Caddy：

```caddyfile
watch.example.com {
    reverse_proxy 127.0.0.1:8080
}
```

Nginx 需要额外转发 WebSocket 升级头：

```nginx
location / {
    proxy_pass http://127.0.0.1:8080;
    proxy_http_version 1.1;
    proxy_set_header Upgrade $http_upgrade;
    proxy_set_header Connection "upgrade";
    proxy_read_timeout 120s;
}
```

部署完成后，在 App「我的 → 一起看」中填写服务器地址（如 `wss://watch.example.com`），点击「测试连接」确认可用。

## 配置

全部通过环境变量配置，均为可选：

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `PORT` | `8080` | 监听端口 |
| `MAX_ROOMS` | `1000` | 同时存在的房间数上限 |
| `MAX_MEMBERS` | `20` | 每个房间的人数上限 |
| `MAX_MSG_PER_SEC` | `20` | 每个连接每秒最多发送的消息数，超出会被断开 |
| `HOST_GRACE_SECONDS` | `30` | 房主断线后保留房主位的秒数 |

## 接口

| 路径 | 说明 |
| --- | --- |
| `/ws` | WebSocket 入口 |
| `/health` | 健康检查，返回 `ok` |

## 本地运行

```bash
cd server
go run .
```

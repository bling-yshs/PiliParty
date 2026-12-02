# 在构建机原生架构上交叉编译，多架构镜像无需 QEMU
FROM --platform=$BUILDPLATFORM golang:1.26-alpine AS build
ARG TARGETOS
ARG TARGETARCH
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY *.go ./
RUN CGO_ENABLED=0 GOOS=$TARGETOS GOARCH=$TARGETARCH \
    go build -trimpath -ldflags="-s -w" -o /out/piliparty-server .

FROM scratch
COPY --from=build /out/piliparty-server /piliparty-server
EXPOSE 8080
USER 65534:65534
ENTRYPOINT ["/piliparty-server"]

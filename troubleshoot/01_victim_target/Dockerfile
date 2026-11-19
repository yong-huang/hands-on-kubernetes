# victim 靶场镜像模板：--build-arg BIN=victim-{db,api,web,fetch} 四次构建
# 全部 FROM scratch + 静态二进制（镜像源 blob 残缺的坑不再踩，见线级 README）
# 两个 Dockerfile 陷阱（都踩过）：
#   1) ARG 在 FROM 之前声明只作用于 FROM 行——阶段内使用必须在 FROM 后再声明一次，
#      否则为空值，COPY .build/ 会把整个目录拷成 /app（"exec /app: is a directory"）
#   2) ENTRYPOINT 的 exec 形式(JSON 数组)不做变量替换——二进制统一拷成固定名 /app
ARG BIN
FROM scratch
ARG BIN
COPY .build/${BIN} /app
ENTRYPOINT ["/app"]

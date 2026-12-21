# 假 GPU 插件镜像：静态编译的单二进制 + scratch 底座
# 不用 alpine/busybox 底座：镜像源拉取的底座 blob 残缺会导致 kind load 失败（见 README Q&A）
FROM scratch
COPY .build/deviceplugin /deviceplugin
ENTRYPOINT ["/deviceplugin"]

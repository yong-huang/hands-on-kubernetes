# 16 · 轻量流量发生器: 让面板与变量有真实数据
# 混合 2xx/404/405 —— 错误率与状态码变量都有素材
import random
import time
import urllib.request

PATHS = ["/", "/healthz", "/slow?delay=0.05", "/nope", "/orders", "/payments"]
while True:
    try:
        urllib.request.urlopen("http://pyshop-api:8000" + random.choice(PATHS), timeout=3)
    except Exception:
        pass
    time.sleep(0.4)

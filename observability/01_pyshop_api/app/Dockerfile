# pyshop-api 容器镜像：实验 02 的 docker-compose 直接 build 本目录。
# 单文件应用，无需多级构建；依赖在构建期装好，运行期零安装。
FROM python:3.13-slim

WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY main.py .

EXPOSE 8000
CMD ["uvicorn", "main:app", "--host", "0.0.0.0", "--port", "8000"]

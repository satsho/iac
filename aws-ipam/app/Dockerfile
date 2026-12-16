FROM docker.io/library/python:3.12-slim
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY . .
RUN useradd -r -m -u 10001 app
USER app
# web と collector で同じイメージを使い、docker-compose.yml の command で切り替える
CMD ["uvicorn", "web:app", "--host", "0.0.0.0", "--port", "8000"]

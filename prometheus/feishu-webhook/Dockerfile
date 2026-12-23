FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

WORKDIR /app

COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt \
    && useradd --create-home --uid 10001 appuser

COPY app.py .
USER appuser

EXPOSE 8081
CMD ["sh", "-c", "exec gunicorn --workers 2 --threads 4 --timeout 30 --bind 0.0.0.0:${PORT:-8081} --access-logfile - --error-logfile - app:app"]

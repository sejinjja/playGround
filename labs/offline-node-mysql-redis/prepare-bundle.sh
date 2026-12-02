#!/usr/bin/env bash
# 인터넷이 연결된 Linux 또는 Google Cloud Shell에서 실행하세요.
# 생성한 node-lab-arm64.tar를 맥의 ~/aaa에 반입한 뒤 다음을 실행하세요.
# cd ~/aaa && tar -xf node-lab-arm64.tar && bash node-lab/start.sh
set -euo pipefail
out="$PWD/node-lab-arm64.tar"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/node-lab"
cd "$work/node-lab"
cat > Dockerfile <<'LAB_FILE'
FROM --platform=$BUILDPLATFORM node:22-alpine AS deps
WORKDIR /app
RUN npm install --no-audit --no-fund --ignore-scripts mysql2@3 redis@5
FROM node:22-alpine
WORKDIR /app
COPY --from=deps /app/node_modules ./node_modules
COPY server.cjs .
USER node
CMD ["node", "server.cjs"]
LAB_FILE
cat > .dockerignore <<'LAB_FILE'
*
!Dockerfile
!server.cjs
LAB_FILE
cat > compose.yaml <<'LAB_FILE'
name: offline-node-lab
services:
  app:
    image: local/node-lab:22
    platform: linux/arm64
    pull_policy: never
    environment:
      DB_PASSWORD: ${LAB_PASSWORD:?Run start.sh}
    ports:
      - "127.0.0.1:${LAB_PORT:-3100}:3000"
    volumes:
      - ./server.cjs:/app/server.cjs:ro
    depends_on:
      mysql:
        condition: service_healthy
      redis:
        condition: service_healthy
  mysql:
    image: mysql:8.4
    platform: linux/arm64
    pull_policy: never
    environment:
      MYSQL_RANDOM_ROOT_PASSWORD: "yes"
      MYSQL_DATABASE: lab
      MYSQL_USER: lab
      MYSQL_PASSWORD: ${LAB_PASSWORD:?Run start.sh}
    volumes:
      - db:/var/lib/mysql
    healthcheck:
      test: ["CMD-SHELL", "MYSQL_PWD=$$MYSQL_PASSWORD mysql -h127.0.0.1 -ulab -Dlab -e 'SELECT 1'"]
      interval: 5s
      timeout: 5s
      retries: 36
  redis:
    image: redis:7-alpine
    platform: linux/arm64
    pull_policy: never
    command: ["redis-server", "--appendonly", "yes"]
    volumes:
      - cache:/data
    healthcheck:
      test: ["CMD", "redis-cli", "ping"]
      interval: 5s
      timeout: 3s
      retries: 20
volumes:
  db:
  cache:
LAB_FILE
cat > server.cjs <<'LAB_FILE'
const http = require('node:http');
const mysql = require('mysql2/promise');
const { createClient } = require('redis');

const pool = mysql.createPool({
  host: 'mysql', user: 'lab', database: 'lab',
  password: process.env.DB_PASSWORD, connectionLimit: 4
});
const redis = createClient({ url: 'redis://redis:6379' });
redis.on('error', err => console.error('Redis:', err.message));

async function start() {
  await redis.connect();
  http.createServer(async (req, res) => {
    res.setHeader('Content-Type', 'application/json; charset=utf-8');
    if (req.url !== '/') {
      res.writeHead(404).end('{}');
      return;
    }
    try {
      const [[row]] = await pool.query('SELECT DATABASE() AS db');
      const visits = await redis.incr('lab:visits');
      res.end(JSON.stringify({ mysql: row.db, redisVisits: visits }));
    } catch (err) {
      console.error(err.message);
      res.writeHead(503).end(JSON.stringify({ error: 'Database connection failed' }));
    }
  }).listen(3000, '0.0.0.0');
}
start().catch(err => { console.error(err.message); process.exitCode = 1; });
LAB_FILE
cat > prepare.sh <<'LAB_FILE'
#!/usr/bin/env bash
set -eu
cd "$(dirname "$0")"
docker buildx build --platform linux/arm64 --load -t local/node-lab:22 .
docker pull --platform linux/arm64 mysql:8.4
docker pull --platform linux/arm64 redis:7-alpine
for image in local/node-lab:22 mysql:8.4 redis:7-alpine; do
  [[ $(docker image inspect --format '{{.Os}}/{{.Architecture}}' "$image") == linux/arm64 ]] || { echo "ARM64 확인 실패: $image"; exit 1; }
done
docker save -o images.tar.tmp local/node-lab:22 mysql:8.4 redis:7-alpine
mv images.tar.tmp images.tar
sha256sum images.tar > images.tar.sha256
echo '준비 완료: images.tar, images.tar.sha256'
LAB_FILE
cat > start.sh <<'LAB_FILE'
#!/bin/bash
set -eu
cd "$(dirname "$0")"
d() { docker --context rancher-desktop "$@"; }
if [[ ! -s images.tar || ! -s images.tar.sha256 ]]; then
  echo 'images.tar와 images.tar.sha256을 start.sh 옆에 놓으세요.' >&2
  exit 1
fi
shasum -a 256 -c images.tar.sha256
d load -i images.tar
if [[ ! -e .env ]]; then
  (umask 077; set -C; printf 'LAB_PASSWORD=%s\n' "$(openssl rand -hex 24)" > .env)
fi
d compose up -d --pull never
url="http://127.0.0.1:${LAB_PORT:-3100}/"
for ((i=0; i<60; i++)); do
  if curl -fsS --max-time 3 "$url"; then printf '\n접속 주소 %s\n' "$url"; exit 0; fi
  sleep 2
done
d compose ps
d compose logs --tail=30 app
exit 1
LAB_FILE
bash prepare.sh
cd "$work"
tar -cf "$out" node-lab
echo "준비 완료: $out"

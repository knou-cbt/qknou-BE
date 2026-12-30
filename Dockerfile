# syntax=docker/dockerfile:1
# 이미지 크기 최적화 원칙: 멀티스테이지 + 최종 이미지에는 "실행에 필요한 것만".
# yarn 캐시는 BuildKit 캐시 마운트로 두어 레이어에 남기지 않고 재빌드 때 재사용.
# (sharing=locked: deps/prod-deps가 병렬로 돌 때 Yarn 1 캐시가 깨지지 않도록 순차 접근)

# ---- deps: 전체 의존성 설치 (빌드용) ----
FROM node:22-alpine AS deps
WORKDIR /app
COPY package.json yarn.lock ./
RUN --mount=type=cache,target=/usr/local/share/.cache/yarn,sharing=locked \
    yarn install --frozen-lockfile

# ---- build: TS 컴파일 ----
FROM node:22-alpine AS build
WORKDIR /app
COPY --from=deps /app/node_modules ./node_modules
COPY . .
RUN yarn build

# ---- prod-deps: 프로덕션 의존성만 설치 후 런타임에 안 쓰는 파일 정리 ----
FROM node:22-alpine AS prod-deps
WORKDIR /app
COPY package.json yarn.lock ./
RUN --mount=type=cache,target=/usr/local/share/.cache/yarn,sharing=locked \
    yarn install --frozen-lockfile --production
# - .map/.d.ts/.ts 소스/.md: node가 실행 중 읽지 않는 파일 (약 220MB)
# - typescript, ts-node: devDependency인데 Yarn 1 --production이 남겨둠. 런타임 미사용
# - 네이티브 애드온의 다른 OS용 바이너리: 최종 이미지는 alpine(linux-musl)만 필요
RUN find node_modules -type f \( \
      -name '*.map' -o -name '*.d.ts' -o -name '*.d.mts' -o -name '*.d.cts' \
      -o \( -name '*.ts' ! -name '*.d.ts' \) -o -name '*.mts' -o -name '*.cts' \
      -o -iname '*.md' -o -iname '*.markdown' \
    \) -delete \
 && rm -rf node_modules/typescript node_modules/ts-node node_modules/.bin/ts* \
 && find node_modules -path '*/prebuilds/*' -maxdepth 4 -type d \
      \( -name 'darwin-*' -o -name 'win32-*' \) -prune -exec rm -rf {} + \
 && find node_modules/@sentry -name 'sentry_cpu_profiler-*.node' \
      \( -name '*-darwin-*' -o -name '*-win32-*' -o -name '*-glibc-*' \) -delete

# ---- runtime: 최종 실행 이미지 ----
FROM node:22-alpine AS runtime
WORKDIR /app
ENV NODE_ENV=production
ENV PORT=9000

# 실행에는 node 바이너리만 필요. 베이스 이미지의 npm/npx/yarn/corepack(약 23MB)은 제거
# root 대신 node 사용자로 실행. New Relic 에이전트 로그·크롤러 로그가 /app 아래에 쓰이므로 소유권도 넘김
RUN rm -rf /usr/local/lib/node_modules /opt/yarn-* \
      /usr/local/bin/npm /usr/local/bin/npx /usr/local/bin/yarn /usr/local/bin/yarnpkg \
      /usr/local/bin/corepack \
 && mkdir -p logs && chown node:node /app logs

COPY --chown=node:node --from=prod-deps /app/node_modules ./node_modules
COPY --chown=node:node --from=build /app/dist ./dist
COPY --chown=node:node package.json ./

USER node

EXPOSE 9000

HEALTHCHECK --interval=30s --timeout=5s --start-period=20s --retries=3 \
  CMD wget -qO- "http://localhost:${PORT}/api/health" || exit 1

CMD ["node", "dist/main"]

# Next.js production image (standalone output): non-root, no package manager, no dependency lifecycle scripts.
# Needs `output: "standalone"` in next.config and a committed package-lock.json.
FROM node:22-alpine@sha256:1314fb30ec37592d5845e5a160d522c0e680972aa534549940b8d73bde88481a AS build
WORKDIR /app
ENV NEXT_TELEMETRY_DISABLED=1
COPY package.json package-lock.json ./
# --ignore-scripts: a compromised dependency (or an injected "postinstall") runs nothing at install time
RUN npm ci --ignore-scripts
COPY . .
RUN mkdir -p public && npm run build

FROM node:22-alpine@sha256:1314fb30ec37592d5845e5a160d522c0e680972aa534549940b8d73bde88481a AS run
WORKDIR /app
ENV NODE_ENV=production NEXT_TELEMETRY_DISABLED=1 HOSTNAME=0.0.0.0 PORT=3000
# Security fixes of the base image; then remove the package managers the server never needs
RUN apk upgrade --no-cache \
  && rm -rf /usr/local/lib/node_modules /usr/local/bin/npm /usr/local/bin/npx /usr/local/bin/corepack \
            /usr/local/bin/yarn /usr/local/bin/yarnpkg /opt/yarn* \
  && addgroup -S -g 10001 app && adduser -S -u 10001 -G app app
# Code stays owned by root: the running process cannot modify it
COPY --from=build /app/.next/standalone ./
COPY --from=build /app/.next/static ./.next/static
COPY --from=build /app/public ./public
RUN mkdir -p .next/cache && chown app:app .next/cache
USER 10001:10001
EXPOSE 3000
CMD ["node", "server.js"]

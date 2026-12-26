#!/usr/bin/env bash
# Збирає гру (/) і адмінку (/admin/) у статику: deploy/shelter.tar.gz
# Використання: SUPABASE_URL=https://<ref>.supabase.co SUPABASE_ANON_KEY=... bash deploy/build.sh
# Гра і адмінка ставляться окремо: у спільному дереві npm змішує версії React,
# і гра падає з "Cannot read properties of null (reading 'useMemo')".
set -euo pipefail
: "${SUPABASE_URL:?}" "${SUPABASE_ANON_KEY:?}"

REPO=$(cd "$(dirname "$0")/.." && pwd)
WORK=${BUILD_DIR:-$(mktemp -d)}
mkdir -p "$WORK/web" "$WORK/admin"
echo "build dir: $WORK"

cd "$REPO"
git ls-files -co --exclude-standard -- package.json apps/mobile packages | tar -cf - -T - | tar -xf - -C "$WORK/web"
git ls-files -co --exclude-standard -- apps/admin | tar -cf - -T - | tar -xf - -C "$WORK/admin" --strip-components=2

build_web() {
  cd "$WORK/web"
  npx -y npm@10 install --no-audit --no-fund
  cd apps/mobile
  rm -rf dist
  EXPO_PUBLIC_SUPABASE_URL="$SUPABASE_URL" EXPO_PUBLIC_SUPABASE_ANON_KEY="$SUPABASE_ANON_KEY" \
    npx expo export --platform web --clear
}
build_admin() {
  cd "$WORK/admin"
  npm install --no-audit --no-fund
  rm -rf out .next
  ADMIN_STATIC=1 NEXT_TELEMETRY_DISABLED=1 \
    NEXT_PUBLIC_SUPABASE_URL="$SUPABASE_URL" NEXT_PUBLIC_SUPABASE_ANON_KEY="$SUPABASE_ANON_KEY" \
    npm run build
}

build_web   > "$WORK/web.log"   2>&1 & W=$!
build_admin > "$WORK/admin.log" 2>&1 & A=$!
ok=1
wait $W || { ok=0; echo "!! web build failed";   tail -30 "$WORK/web.log"; }
wait $A || { ok=0; echo "!! admin build failed"; tail -30 "$WORK/admin.log"; }
[ $ok = 1 ] || exit 1

SITE="$WORK/site"
rm -rf "$SITE"
cp -r "$WORK/web/apps/mobile/dist" "$SITE"
cp -r "$WORK/admin/out" "$SITE/admin"
tar -czf "$REPO/deploy/shelter.tar.gz" -C "$SITE" .
echo "OK: deploy/shelter.tar.gz"

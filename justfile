# Recipes run under sh (Git Bash on Windows). `just` lists them.

set shell := ["sh", "-cu"]

# List available recipes
default:
    @just --list

# Build the image locally (same tag the CI gate uses)
build:
    docker build -t handbrake:smoke-amd64 .

# Build and boot the container locally (Ctrl-C to stop; WebUI on 3000/HTTP, 3001/HTTPS)
smoke: build
    docker run --rm -it --name hb-smoke -p 3000:3000 -p 3001:3001 handbrake:smoke-amd64

# Build the optional Dockerfile.gpu variant on the local image (long, amd64 only, never published)
build-gpu-full: build
    docker build -f Dockerfile.gpu -t handbrake:gpu-full \
      --build-arg BASE_IMAGE=handbrake:smoke-amd64 .

# End-to-end watch-folder test against a running `just smoke` container
convert-test:
    ffmpeg -v error -y -f lavfi -i testsrc=size=320x240:rate=15:duration=2 -c:v libx264 -pix_fmt yuv420p /tmp/hb-smoke.mkv
    docker cp /tmp/hb-smoke.mkv hb-smoke:/watch/hb-smoke.mkv
    docker exec hb-smoke chown abc:abc /watch/hb-smoke.mkv
    @echo "dropped /watch/hb-smoke.mkv, follow it with: docker logs -f hb-smoke"

parity_user := "parity"
parity_password := "parity-secret"

# Boot a throwaway container with every parity feature on (WebUI on 3101/HTTPS).
# Mirrors the CI feature-parity gate.
parity: build
    -docker rm -f hb-parity
    docker run -d --name hb-parity -p 3100:3000 -p 3101:3001 \
      -e CUSTOM_USER={{parity_user}} -e PASSWORD={{parity_password}} \
      -e WEB_TERMINAL=1 -e WEB_NOTIFICATION=1 \
      -e WEB_FILE_MANAGER_DENIED_PATHS=/output/private \
      -e AUTOMATED_CONVERSION_STAGING_DIR=/staging \
      handbrake:smoke-amd64
    @echo "https://localhost:3101/  ({{parity_user}} / {{parity_password}}), stop with: docker rm -f hb-parity"

# Assert the parity surface of a running `just parity` container
parity-check:
    curl -k -s -o /dev/null -w 'anonymous      -> %{http_code}\n' https://localhost:3101/
    curl -k -s -u "{{parity_user}}:{{parity_password}}" -o /dev/null -w 'authenticated  -> %{http_code}\n' https://localhost:3101/
    curl -k -s -u "{{parity_user}}:{{parity_password}}" -o /dev/null -w 'file manager   -> %{http_code}\n' https://localhost:3101/api/files/
    docker exec hb-parity sh -c 'stat -c "xterm %A" /usr/bin/xterm; pgrep -x dunst >/dev/null && echo "dunst running"; grep -c handbrake-terminal /etc/xdg/openbox/rc.xml | sed "s/^/keybinds /"'
    @echo "expected: 401, 200, 200, xterm -rwxr-xr-x, dunst running, keybinds 1"

# Lint the Dockerfile (same ignores as CI)
hadolint:
    hadolint Dockerfile --ignore DL3008 --ignore DL3009

# ShellCheck every shipped script (honor shebangs; no --shell override, like CI)
shellcheck:
    find rootfs -type f \( -name '*.sh' -o -name 'run' -o -name 'autostart' \) -print0 \
      | xargs -0 shellcheck -S warning -x -e SC1091

# Validate every XML file (Unraid template etc.)
xml:
    find . -name '*.xml' -not -path './.git/*' -print0 | xargs -0 -r xmllint --noout

# Reject CR characters in anything that ships into the Linux image
lf:
    ! grep -rlI "$(printf '\r')" rootfs .github/assets/banner-raw.txt .github/workflows

# Full pre-push chain: every lint CI runs
check: hadolint shellcheck xml lf
    @echo "All lint checks passed."

# Secret-scan the working tree
secrets:
    gitleaks dir . --redact --no-banner

# Re-record docs/handbrake-capabilities.md inputs from a built image
caps:
    docker run --rm --entrypoint sh handbrake:smoke-amd64 -c 'cat /usr/local/share/handbrake-version.txt'
    docker run --rm --entrypoint sh handbrake:smoke-amd64 -c "sed -n '/-e, --encoder/,/^[[:space:]]*-[a-zA-Z-]/p' /usr/local/share/handbrake-cli-help.txt"

# Regenerate the README banner pair
banner:
    node .github/assets/gen-banner.mjs

# Scaffold release notes for a version, e.g. `just notes 1.1.0`
notes version:
    printf '## ✨ Added\n\n## ⚡ Improved\n\n## 🐛 Fixed\n' > .github/release-notes/v{{version}}.md
    @echo "Wrote .github/release-notes/v{{version}}.md. Edit it, then commit; tag only once the release is approved."

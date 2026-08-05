#!/usr/bin/env bash
#===============================================================================
# release.sh — cut a tagged release with correct, self-consistent checksums
#
#   The ordering here matters. The installer embeds the provisioner's checksum,
#   so the provisioner must be hashed FIRST, that hash written into the
#   installer, and only THEN can the installer itself be hashed. Doing it in
#   any other order publishes a checksum that no longer matches the file.
#
#   Usage:
#     ./release.sh v1.0.0 youruser your-repo
#===============================================================================
set -Eeuo pipefail

TAG="${1:-}"
GH_USER="${2:-}"
GH_REPO="${3:-}"

if [[ -z "$TAG" || -z "$GH_USER" || -z "$GH_REPO" ]]; then
  echo "Usage: ./release.sh <tag> <github-user> <github-repo>"
  echo "Example: ./release.sh v1.0.0 sohel ghost-vps-installer"
  exit 1
fi

[[ "$TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Tag must look like v1.2.3"; exit 1; }
[[ -f self-install-ghost.sh && -f ghost-provision.sh ]] || { echo "Run from the repo root."; exit 1; }

if [[ -n "$(git status --porcelain 2>/dev/null)" ]]; then
  echo "Working tree is dirty — commit or stash first."; exit 1
fi

echo "==> Preparing ${TAG} for ${GH_USER}/${GH_REPO}"

# 1. Point the installer at this repo and pin it to this tag.
sed -i "s|^GITHUB_USER=.*|GITHUB_USER=\"\${GHOST_INSTALLER_USER:-${GH_USER}}\"|" self-install-ghost.sh
sed -i "s|^GITHUB_REPO=.*|GITHUB_REPO=\"\${GHOST_INSTALLER_REPO_NAME:-${GH_REPO}}\"|" self-install-ghost.sh
sed -i "s|^REPO_REF=.*|REPO_REF=\"\${GHOST_INSTALLER_REF:-${TAG}}\"|" self-install-ghost.sh

# 2. Hash the provisioner, then embed that hash in the installer.
PROV_SHA="$(sha256sum ghost-provision.sh | cut -d' ' -f1)"
sed -i "s|^PROVISIONER_SHA256=.*|PROVISIONER_SHA256=\"\${GHOST_PROVISIONER_SHA256:-${PROV_SHA}}\"|" self-install-ghost.sh
echo "    provisioner sha256: ${PROV_SHA}"

# 3. Only now is the installer final, so hash it.
INST_SHA="$(sha256sum self-install-ghost.sh | cut -d' ' -f1)"
echo "    installer   sha256: ${INST_SHA}"

# 4. Publish both in a file users can verify against.
cat > CHECKSUMS.txt <<EOF
# ${TAG} — verify before running
# curl -fsSL https://raw.githubusercontent.com/${GH_USER}/${GH_REPO}/${TAG}/self-install-ghost.sh -o install.sh
# sha256sum install.sh
${INST_SHA}  self-install-ghost.sh
${PROV_SHA}  ghost-provision.sh
EOF

# 5. Refresh the install command shown in the README.
if [[ -f README.md ]]; then
  sed -i "s|raw.githubusercontent.com/[^/]*/[^/]*/[^/]*/self-install-ghost.sh|raw.githubusercontent.com/${GH_USER}/${GH_REPO}/${TAG}/self-install-ghost.sh|g" README.md
fi

bash -n self-install-ghost.sh && bash -n ghost-provision.sh
echo "==> Syntax OK"

git add -A
git commit -m "Release ${TAG}"
git tag -a "$TAG" -m "Release ${TAG}"

cat <<EOF

==> Staged locally. Push with:

    git push origin main
    git push origin ${TAG}

==> Then create the GitHub release:

    gh release create ${TAG} \\
      --title "${TAG}" \\
      --notes-file CHANGELOG.md \\
      self-install-ghost.sh ghost-provision.sh CHECKSUMS.txt

==> Install command for this release:

    curl -fsSL https://raw.githubusercontent.com/${GH_USER}/${GH_REPO}/${TAG}/self-install-ghost.sh \\
      | sudo bash -s -- --domain blog.example.com

EOF

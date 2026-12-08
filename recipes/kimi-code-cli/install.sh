#!/usr/bin/env bash
set -euo pipefail

# Kimi Code CLI (Moonshot AI) — binaire `kimi`, agent de terminal lié au type
# d'agent `kimi` du portail. Même moule que copilot-cli / gemini-cli : paquet npm
# global, wrapper dans /usr/local/bin, PATH dans profile.d.
#
# Paquet officiel : @moonshot-ai/kimi-code (bin `kimi`, engines node >= 22.19.0).
# L'installateur curl de code.kimi.com existe aussi, mais il installe sous le HOME
# de root au build : on garde npm, cohérent avec les autres agents CLI.
#
# Données (config.toml, mcp.json, sessions, auth) : $KIMI_CODE_HOME, défaut
# ~/.kimi-code — persisté par le memory_volume de recipe.meta.yaml. Le portail y
# écrit mcp.json (config MCP du type d'agent `kimi`).

VERSION="${VERSION:-2.9.1}"

if ! command -v npm &>/dev/null; then
    echo "ERROR: npm not found. Add the nodejs recipe first (Kimi Code CLI requiert Node.js 22.19+)." >&2
    exit 1
fi

# Garde de version Node : en dessous de 22.19, le paquet s'installe mais le
# binaire échoue au premier lancement. Mieux vaut échouer ici, au build.
NODE_VERSION="$(node -p 'process.versions.node' 2>/dev/null || echo 0.0.0)"
NODE_MAJOR="${NODE_VERSION%%.*}"
NODE_MINOR="$(echo "$NODE_VERSION" | cut -d. -f2)"
if [ "$NODE_MAJOR" -lt 22 ] || { [ "$NODE_MAJOR" -eq 22 ] && [ "$NODE_MINOR" -lt 19 ]; }; then
    echo "ERROR: Node.js ${NODE_VERSION} trop ancien — Kimi Code CLI requiert >= 22.19.0." >&2
    exit 1
fi

echo "==> Installing Kimi Code CLI (@moonshot-ai/kimi-code@${VERSION})"
npm install -g "@moonshot-ai/kimi-code@${VERSION}"

# 1. Localiser le binaire (npm bin -g supprimé en npm 9+ → prefix)
KIMI_BIN=""
NPM_BIN_DIR="$(npm prefix -g 2>/dev/null)/bin"
[ -f "${NPM_BIN_DIR}/kimi" ] && KIMI_BIN="${NPM_BIN_DIR}/kimi"

if [ -z "$KIMI_BIN" ]; then
    KIMI_BIN="$(command -v kimi 2>/dev/null || true)"
fi

if [ -z "$KIMI_BIN" ]; then
    echo "ERROR: kimi binary not found after install — PATH=${PATH}" >&2
    exit 1
fi

echo "==> Found kimi at ${KIMI_BIN}"

# 2. Wrapper /usr/local/bin/kimi — traversé par tous les chemins d'appel, y
#    compris les sessions tmux du portail qui ne sourcent pas profile.d.
#    L'auto-mise à jour est coupée ICI : le paquet est global (root), l'utilisateur
#    du workspace ne peut pas le réécrire, et la version doit rester celle de la
#    recette (bump de la recette = changement tracé).
if [ "$KIMI_BIN" != "/usr/local/bin/kimi" ]; then
    cat > /usr/local/bin/kimi <<WRAPPER
#!/usr/bin/env bash
export KIMI_CODE_NO_AUTO_UPDATE="\${KIMI_CODE_NO_AUTO_UPDATE:-1}"
exec "${KIMI_BIN}" "\$@"
WRAPPER
    chmod +x /usr/local/bin/kimi
fi

# 3. PATH + désactivation de l'auto-update pour les shells de login
NPM_BIN_PATH="$(dirname "$KIMI_BIN")"
cat > /etc/profile.d/kimi-code-cli.sh <<PROFILE
# Added by kimi-code-cli devcontainer recipe
export PATH="\${PATH:+\$PATH:}${NPM_BIN_PATH}"
export KIMI_CODE_NO_AUTO_UPDATE=1
PROFILE
chmod +x /etc/profile.d/kimi-code-cli.sh

# 4. Vérification NON bloquante (stdin coupé, temps borné)
KIMI_VERSION="$(timeout 15 kimi --version </dev/null 2>/dev/null || echo 'installed')"
echo "==> Kimi Code CLI: ${KIMI_VERSION}"

# 5. Auth à l'usage, aucun secret stocké ici : lancer `kimi` puis /login.
echo "==> Auth Kimi : lancez 'kimi' puis /login. Données : ~/.kimi-code (persisté sur volume)."

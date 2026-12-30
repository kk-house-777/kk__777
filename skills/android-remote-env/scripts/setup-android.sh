#!/bin/bash
# ================================================================
# Claude Code Web (クラウドセッション) 用 Android セットアップスクリプト
#
# 使い方は skill の SKILL.md を参照。
#
# 設定は $HOME 配下に書く。リポジトリ内に作るのは local.properties だけ。
# ================================================================
set -euo pipefail

# ---- Gradle: Maven Central を Google のミラーに向ける ----
mkdir -p ~/.gradle/init.d
cat > ~/.gradle/init.d/maven-central-mirror.gradle <<'EOF'
def MIRROR = 'https://maven-central.storage-download.googleapis.com/maven2/'
def CENTRAL_URLS = ['https://repo.maven.apache.org/maven2', 'https://repo1.maven.org/maven2']

def mirror = { RepositoryHandler repos ->
    repos.configureEach { repo ->
        if (repo instanceof MavenArtifactRepository &&
            repo.url.toString().replaceAll('/+$', '') in CENTRAL_URLS) {
            repo.url = MIRROR
        }
    }
}

beforeSettings { settings ->
    mirror(settings.buildscript.repositories)
    mirror(settings.pluginManagement.repositories)
    mirror(settings.dependencyResolutionManagement.repositories)
}

allprojects {
    mirror(buildscript.repositories)
    mirror(repositories)
}
EOF

# ================================================================
# Android SDK / Gradle のセットアップ
#
# 実行した場所の配下から gradlew を探し (環境のセットアップでは全リポジトリの親で動く)、
# 見つかったもの全てをセットアップ対象にする。対象を絞りたい場合だけ
# PROJECT_DIR 環境変数で明示する。
# ================================================================

# ---- セットアップ対象の検出 (gradlew のあるディレクトリ全て) ----
if [ -n "${PROJECT_DIR:-}" ]; then
    PROJECT_DIRS="$(cd "$PROJECT_DIR" && pwd)"
else
    PROJECT_DIRS="$(find . \( -name .git -o -name build -o -name node_modules \) -prune \
                         -o -name gradlew -type f -print 2>/dev/null \
                    | while read -r f; do (cd "$(dirname "$f")" && pwd); done \
                    | sort -u)"
fi
if [ -z "$PROJECT_DIRS" ]; then
    # 環境のキャッシュは Android 以外のリポジトリのセッションでも作られるので、SDK までは入れておく
    echo "[setup] WARN: gradlew が見つかりません。SDK と Gradle の設定だけ行います" >&2
fi
export PROJECT_DIRS

echo "[setup] Gradle projects:"
echo "$PROJECT_DIRS" | sed 's/^/[setup]   /'

python3 - <<'PYEOF'
import hashlib
import os, re, subprocess, sys, tempfile, zipfile, shutil, time
import urllib.request, urllib.error

STARTED_AT = time.monotonic()

JAVA_HOME = os.environ['JAVA_HOME']

# ================================================================
# 設定値
# ================================================================

PROJECT_DIRS = [d for d in os.environ['PROJECT_DIRS'].splitlines() if d.strip()]
ANDROID_HOME = os.path.expanduser('~/android-sdk')
GRADLE_HOME  = os.path.expanduser('~/.gradle')

# Android SDK
# platform / build-tools は事前に入れない。必要なバージョンはプロジェクトの
# compileSdk と AGP のバージョンで決まり、AGP がビルド時に自動ダウンロードする。
# ここで用意するのはその自動ダウンロードの前提となる cmdline-tools と
# ライセンス受諾だけ。
CMDLINE_TOOLS_URL     = 'https://dl.google.com/android/repository/commandlinetools-linux-14742923_latest.zip'
ANDROID_SDK_LICENSE   = '24333f8a63b6825ea9c5514f83c2829b004d1fee'

# Android CLI
ANDROID_CLI_URL       = 'https://dl.google.com/android/cli/latest/linux_x86_64/android'
ANDROID_CLI_BIN_DIR   = os.path.expanduser('~/.local/bin')

# その他
DOWNLOAD_MAX_RETRIES  = 3
# セットアップ全体が約 5 分を超えると環境がキャッシュされないので、依存解決はここで打ち切る
SETUP_BUDGET_SEC      = 240
DOWNLOAD_TIMEOUT      = 60
SYS_CA_PATH           = '/etc/ssl/certs/ca-certificates.crt'

# Gradle に渡す truststore。既製のものがあればそれを使う
READY_MADE_TRUSTSTORE = '/root/.ccr/java-truststore.p12'
SHARED_TRUSTSTORE     = os.path.join(GRADLE_HOME, 'ccr-truststore.p12')
TRUSTSTORE_PASSWORD   = 'changeit'

# JVM ヒープ配分 (コンテナのメモリ上限に対する比率)
MEM_NATIVE_RESERVE_GIB = 2    # aapt2 / native / OS 用に確保して配分対象から除外する
MEM_DAEMON_RATIO       = 0.55 # Gradle デーモンのヒープ
MEM_KOTLIN_RATIO       = 0.20 # Kotlin コンパイルデーモンのヒープ

# ================================================================

def domain_of(url):
    m = re.match(r'https?://([^/]+)/', url)
    return m.group(1) if m else url

def fail_network(url, err):
    print(f"[setup] ERROR: ネットワーク障害でアーティファクト取得に失敗: "
          f"domain={domain_of(url)} url={url} error={err}", file=sys.stderr)
    sys.exit(1)

# プロキシ経由だと接続が途中で切られても urllib は例外を出さないことがある。
# その場合ファイルは切り詰められた状態で残り、後続の zipfile.ZipFile が
# BadZipFile を投げてセットアップごと落ちる (リトライもされない)。
# Content-Length と実サイズを突き合わせ、zip なら展開可能かも検証して、
# 不整合はリトライ対象の失敗として扱う。
def download_with_retry(url, dest, max_retries=DOWNLOAD_MAX_RETRIES, expect_zip=False):
    last_err = None
    for attempt in range(max_retries):
        try:
            with urllib.request.urlopen(url, timeout=DOWNLOAD_TIMEOUT) as r:
                expected = r.headers.get('Content-Length')
                expected = int(expected) if expected and expected.isdigit() else None
                with open(dest, 'wb') as f:
                    shutil.copyfileobj(r, f)
            got = os.path.getsize(dest)
            if expected is not None and got != expected:
                raise IOError(f'truncated download: {got}/{expected} bytes')
            if expect_zip:
                with zipfile.ZipFile(dest):
                    pass
            return True
        except urllib.error.HTTPError as e:
            if e.code == 404:
                return False
            last_err = e
            if e.code in (403, 429, 500, 502, 503, 504):
                time.sleep(0.5 + attempt * 0.5)
                continue
            fail_network(url, e)
        except Exception as e:
            last_err = e
            print(f'[setup] WARN: download failed ({e}); retrying '
                  f'{attempt + 1}/{max_retries}: {url}', file=sys.stderr)
            if os.path.exists(dest):
                try: os.unlink(dest)
                except OSError: pass
            time.sleep(0.5 + attempt * 0.5)
    fail_network(url, last_err)

# ---- 1. Anthropic CA の取り込み ----
# システムの CA バンドルから Anthropic (プロキシの TLS 傍受) CA を取り出す
def anthropic_ca_pems():
    if not os.path.exists(SYS_CA_PATH):
        return []
    pems = []
    for pem in re.findall(r'-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----',
                          open(SYS_CA_PATH).read(), re.DOTALL):
        subj = subprocess.run(['openssl', 'x509', '-noout', '-subject'],
                              input=pem, capture_output=True, text=True).stdout
        if 'Anthropic' not in subj:
            continue
        cn = re.search(r'CN\s*=\s*([^\n,]+)', subj)
        alias = cn.group(1).strip().lower().replace(' ', '-') if cn else 'anthropic-ca'
        pems.append((alias, pem))
    return pems

def keytool_import(keytool, keystore, storepass, alias, pem, storetype=None):
    listed = [keytool, '-list', '-alias', alias, '-keystore', keystore,
              '-storepass', storepass]
    if storetype:
        listed += ['-storetype', storetype]
    if subprocess.run(listed, capture_output=True).returncode == 0:
        return
    with tempfile.NamedTemporaryFile(mode='w', suffix='.pem', delete=False) as tmp:
        tmp.write(pem); tmp_path = tmp.name
    cmd = [keytool, '-import', '-trustcacerts', '-noprompt',
           '-alias', alias, '-file', tmp_path,
           '-keystore', keystore, '-storepass', storepass]
    if storetype:
        cmd += ['-storetype', storetype]
    subprocess.run(cmd, capture_output=True)
    os.unlink(tmp_path)

# JAVA_HOME の cacerts に入れる (JAVA_HOME の JDK を直接使うツール向け)
def import_anthropic_ca(jdk_path):
    cacerts = os.path.realpath(os.path.join(jdk_path, 'lib', 'security', 'cacerts'))
    keytool = os.path.join(jdk_path, 'bin', 'keytool')
    if not (os.path.exists(cacerts) and os.path.exists(keytool)):
        return
    for alias, pem in anthropic_ca_pems():
        keytool_import(keytool, cacerts, 'changeit', alias, pem)

# Gradle に渡す共有 truststore を用意する。
#
# gradle/gradle-daemon-jvm.properties で JAVA_HOME と違うバージョンの JDK が
# 指定されていると、Gradle はその JDK を自動取得してデーモンに使う。
# 取得された JDK の cacerts には Anthropic CA が無いため、そのままだと
# デーモン側の HTTPS が PKIX エラーになり、settings.gradle.kts の
# プラグイン解決が "plugin was not found" として失敗する。
# JAVA_HOME の cacerts を書き換えるだけでは足りないので、公開 CA + Anthropic CA
# を含む truststore を作り、JAVA_TOOL_OPTIONS で全 JVM に渡す。
def prepare_shared_truststore(jdk_path):
    if os.path.exists(READY_MADE_TRUSTSTORE):
        return READY_MADE_TRUSTSTORE
    pems = anthropic_ca_pems()
    if not pems:
        return None
    keytool = os.path.join(jdk_path, 'bin', 'keytool')
    cacerts = os.path.realpath(os.path.join(jdk_path, 'lib', 'security', 'cacerts'))
    if not (os.path.exists(keytool) and os.path.exists(cacerts)):
        return None
    os.makedirs(GRADLE_HOME, exist_ok=True)
    if not os.path.exists(SHARED_TRUSTSTORE):
        # cacerts の形式 (JKS/PKCS12) に依らず PKCS12 に変換してコピーする
        r = subprocess.run([keytool, '-importkeystore', '-noprompt',
                            '-srckeystore', cacerts, '-srcstorepass', 'changeit',
                            '-destkeystore', SHARED_TRUSTSTORE,
                            '-deststoretype', 'PKCS12',
                            '-deststorepass', TRUSTSTORE_PASSWORD],
                           capture_output=True, text=True)
        if r.returncode != 0 or not os.path.exists(SHARED_TRUSTSTORE):
            print(f'[setup] WARN: truststore の作成に失敗: {r.stderr.strip()}', file=sys.stderr)
            return None
    for alias, pem in pems:
        keytool_import(keytool, SHARED_TRUSTSTORE, TRUSTSTORE_PASSWORD, alias, pem,
                       storetype='PKCS12')
    return SHARED_TRUSTSTORE

import_anthropic_ca(JAVA_HOME)
truststore = prepare_shared_truststore(JAVA_HOME)
if truststore:
    print(f'[setup] Using Java truststore: {truststore}')
else:
    print('[setup] No Anthropic CA found; skipping truststore setup')

def java_tool_options(base=None):
    opts = (base if base is not None else os.environ.get('JAVA_TOOL_OPTIONS', '')).strip()
    if not truststore or '-Djavax.net.ssl.trustStore=' in opts:
        return opts
    added = (f'-Djavax.net.ssl.trustStore={truststore} '
             f'-Djavax.net.ssl.trustStorePassword={TRUSTSTORE_PASSWORD} '
             f'-Djavax.net.ssl.trustStoreType=PKCS12')
    return f'{opts} {added}'.strip()

# ---- 2. Gradle / Kotlin デーモンのヒープをコンテナのメモリ上限に合わせる ----
# リポジトリの gradle.properties は開発マシン向けに大きなヒープ
# (例: -Xmx10g + kotlin daemon 3g) を指定していることが多い。
# Claude Code Web のコンテナは cgroup で 13GiB 前後に制限されているため、
# そのままだと Gradle デーモン + Kotlin デーモン + aapt2 が上限を超え、
# カーネルの OOM killer にデーモンを殺されて
# "Gradle build daemon disappeared unexpectedly" でビルドが落ちる。
#
# GRADLE_USER_HOME (~/.gradle) の gradle.properties はプロジェクトの
# gradle.properties より優先されるので、リポジトリを一切変更せずに上書きできる。
#
# 注意: `free` / MemTotal はホストの値を返し cgroup 制限を反映しないため、
# 必ず cgroup の上限を読む。
MANAGED_BEGIN = '# >>> claude-code-web android setup (managed) >>>'
MANAGED_END   = '# <<< claude-code-web android setup (managed) <<<'

def _read_int(path):
    try:
        v = open(path).read().strip()
        return int(v) if v.isdigit() else None
    except OSError:
        return None

def cgroup_memory_limit():
    """このプロセスに効いている cgroup のメモリ上限 (bytes) を返す。無ければ None。"""
    UNLIMITED = 1 << 60
    candidates = []
    try:
        lines = open('/proc/self/cgroup').read().splitlines()
    except OSError:
        lines = []
    v2_path, v1_path = '/', '/'
    for line in lines:
        parts = line.split(':', 2)
        if len(parts) != 3:
            continue
        _, ctrl, path = parts
        if ctrl == '':
            v2_path = path or '/'
        elif 'memory' in ctrl.split(','):
            v1_path = path or '/'
    # cgroup v2: 自分の階層から root まで遡って一番厳しい値を採用
    rel = v2_path.strip('/')
    segs = rel.split('/') if rel else []
    for i in range(len(segs), -1, -1):
        candidates.append(_read_int(os.path.join('/sys/fs/cgroup', *segs[:i], 'memory.max')))
    # cgroup v1
    rel = v1_path.strip('/')
    segs = rel.split('/') if rel else []
    for i in range(len(segs), -1, -1):
        candidates.append(_read_int(
            os.path.join('/sys/fs/cgroup/memory', *segs[:i], 'memory.limit_in_bytes')))
    vals = [c for c in candidates if c and c < UNLIMITED]
    if not vals:
        return None
    return min(vals)

def total_memory_bytes():
    limit = cgroup_memory_limit()
    if limit:
        return limit, 'cgroup'
    try:
        for line in open('/proc/meminfo'):
            if line.startswith('MemTotal:'):
                return int(line.split()[1]) * 1024, '/proc/meminfo'
    except OSError:
        pass
    return None, None

def configure_gradle_memory():
    total, src = total_memory_bytes()
    if not total:
        print('[setup] WARN: メモリ上限を検出できず、ヒープ設定をスキップします', file=sys.stderr)
        return
    gib = total / (1 << 30)
    budget = max(gib - MEM_NATIVE_RESERVE_GIB, 1.0)
    daemon_gb = max(int(budget * MEM_DAEMON_RATIO), 2)
    kotlin_gb = max(int(budget * MEM_KOTLIN_RATIO), 1)
    metaspace = '1g' if gib >= 8 else '512m'
    cpus = os.cpu_count() or 2
    workers = min(cpus, max(2, int(gib // 3)))

    # 環境変数で上書きできるようにしておく
    daemon_xmx = os.environ.get('GRADLE_DAEMON_XMX', f'{daemon_gb}g')
    kotlin_xmx = os.environ.get('KOTLIN_DAEMON_XMX', f'{kotlin_gb}g')
    workers = int(os.environ.get('GRADLE_WORKERS_MAX', workers))

    block = [
        MANAGED_BEGIN,
        f'# container memory limit: {gib:.1f} GiB (from {src}), cpus: {cpus}',
        f'org.gradle.jvmargs=-Xmx{daemon_xmx} -XX:MaxMetaspaceSize={metaspace} '
        f'-Dfile.encoding=UTF-8 -XX:+UseParallelGC',
        f'kotlin.daemon.jvmargs=-Xmx{kotlin_xmx} -XX:MaxMetaspaceSize=512m',
        f'org.gradle.workers.max={workers}',
        MANAGED_END,
    ]

    os.makedirs(GRADLE_HOME, exist_ok=True)
    props = os.path.join(GRADLE_HOME, 'gradle.properties')
    kept, skipping = [], False
    if os.path.exists(props):
        for line in open(props).read().splitlines():
            if line.strip() == MANAGED_BEGIN:
                skipping = True
                continue
            if line.strip() == MANAGED_END:
                skipping = False
                continue
            if not skipping:
                kept.append(line)
    while kept and not kept[-1].strip():
        kept.pop()
    with open(props, 'w') as f:
        f.write('\n'.join(kept + block) + '\n')
    print(f'[setup] Gradle heap capped for {gib:.1f} GiB container: '
          f'daemon=-Xmx{daemon_xmx}, kotlin=-Xmx{kotlin_xmx}, workers.max={workers}')

configure_gradle_memory()

# ---- 3. Android SDK (cmdline-tools + ライセンス受諾のみ) ----
os.makedirs(ANDROID_HOME, exist_ok=True)
cmdline_dir = os.path.join(ANDROID_HOME, 'cmdline-tools', 'latest')
if not os.path.exists(os.path.join(cmdline_dir, 'bin', 'sdkmanager')):
    z = os.path.join(ANDROID_HOME, 'cmdline.zip')
    download_with_retry(CMDLINE_TOOLS_URL, z, expect_zip=True)
    with zipfile.ZipFile(z) as zf:
        zf.extractall(ANDROID_HOME)
    os.unlink(z)
    extracted = os.path.join(ANDROID_HOME, 'cmdline-tools')
    tmp = os.path.join(ANDROID_HOME, '_cmdline-tools-tmp')
    os.rename(extracted, tmp)
    os.makedirs(extracted, exist_ok=True)
    shutil.move(tmp, cmdline_dir)
    os.chmod(os.path.join(cmdline_dir, 'bin', 'sdkmanager'), 0o755)

# ライセンスを事前に受諾しておく。これが無いと AGP の SDK 自動ダウンロードが
# 対話プロンプトで止まって失敗する。
licenses_dir = os.path.join(ANDROID_HOME, 'licenses')
os.makedirs(licenses_dir, exist_ok=True)
license_file = os.path.join(licenses_dir, 'android-sdk-license')
if ANDROID_SDK_LICENSE not in (open(license_file).read() if os.path.exists(license_file) else ''):
    with open(license_file, 'a') as f:
        f.write(f'\n{ANDROID_SDK_LICENSE}\n')

# ---- 4. Android CLI ----
def install_android_cli():
    android_cli = os.path.join(ANDROID_CLI_BIN_DIR, 'android')
    if os.path.exists(android_cli):
        return
    os.makedirs(ANDROID_CLI_BIN_DIR, exist_ok=True)
    tmp = android_cli + '.part'
    if not download_with_retry(ANDROID_CLI_URL, tmp):
        print(f'[setup] WARN: Android CLI が見つかりません: {ANDROID_CLI_URL}', file=sys.stderr)
        return
    os.chmod(tmp, 0o755)
    os.replace(tmp, android_cli)
    # 本体は初回起動時にダウンロードされるため、ここで済ませておく
    result = subprocess.run([android_cli, '--no-metrics', '--version'],
                            env={**os.environ, 'JAVA_TOOL_OPTIONS': java_tool_options()})
    if result.returncode != 0:
        print('[setup] WARN: Android CLI の初回起動に失敗しました', file=sys.stderr)

install_android_cli()

# ---- 5. ANDROID_HOME / PATH / JAVA_TOOL_OPTIONS export ----
export_lines = [
    f'export ANDROID_HOME="{ANDROID_HOME}"',
    f'export PATH="$PATH:{ANDROID_CLI_BIN_DIR}"',
]
if truststore:
    # セットアップ後の手動ビルドでも自動取得された JDK が CA を信頼できるようにする
    export_lines.append(
        'export JAVA_TOOL_OPTIONS="${JAVA_TOOL_OPTIONS:+$JAVA_TOOL_OPTIONS }'
        f'-Djavax.net.ssl.trustStore={truststore} '
        f'-Djavax.net.ssl.trustStorePassword={TRUSTSTORE_PASSWORD} '
        '-Djavax.net.ssl.trustStoreType=PKCS12"')
for env_target in filter(None, [os.environ.get('CLAUDE_ENV_FILE'), os.path.expanduser('~/.bashrc')]):
    content = open(env_target).read() if os.path.exists(env_target) else ''
    missing = [l for l in export_lines if l not in content]
    if missing:
        with open(env_target, 'a') as f:
            f.write('\n'.join(missing) + '\n')

# ---- 6. Gradle wrapper の distribution を事前ステージング ----
# Gradle wrapper の内蔵 HTTP クライアントは services.gradle.org から
# 間欠的に 503 を受ける環境がある。Python の urllib は問題なく取得できるため、
# 事前に ~/.gradle/wrapper/dists/<name>/<hash>/<file> に配置しておく。
def stage_gradle_distribution(project_dir):
    wrapper_props = os.path.join(project_dir, 'gradle', 'wrapper', 'gradle-wrapper.properties')
    if not os.path.exists(wrapper_props):
        return
    props = {}
    for line in open(wrapper_props):
        line = line.strip()
        if not line or line.startswith('#') or '=' not in line:
            continue
        k, v = line.split('=', 1)
        props[k.strip()] = v.strip().replace('\\:', ':').replace('\\=', '=')
    dist_url = props.get('distributionUrl')
    if not dist_url:
        return
    dist_filename = dist_url.rsplit('/', 1)[-1]
    # Gradle wrapper の PathAssembler#getHash と同等: MD5(URL) を BigInteger 経由で base36 化
    md5_hex = hashlib.md5(dist_url.encode()).hexdigest()
    n = int(md5_hex, 16)
    dist_hash = ''
    if n == 0:
        dist_hash = '0'
    else:
        alphabet = '0123456789abcdefghijklmnopqrstuvwxyz'
        while n > 0:
            n, r = divmod(n, 36)
            dist_hash = alphabet[r] + dist_hash
    name_no_ext = dist_filename[:-4] if dist_filename.endswith('.zip') else dist_filename
    cache_dir = os.path.join(GRADLE_HOME, 'wrapper', 'dists', name_no_ext, dist_hash)
    os.makedirs(cache_dir, exist_ok=True)
    zip_path = os.path.join(cache_dir, dist_filename)
    ok_marker = os.path.join(cache_dir, dist_filename + '.ok')
    extracted_dir = os.path.join(cache_dir, name_no_ext)
    if os.path.exists(extracted_dir) or os.path.exists(ok_marker):
        return
    for stale in (zip_path + '.part', zip_path + '.lck'):
        if os.path.exists(stale):
            try: os.unlink(stale)
            except OSError: pass
    if not os.path.exists(zip_path):
        download_with_retry(dist_url, zip_path, expect_zip=True)

# ---- 7. local.properties ----
def write_local_properties(project_dir):
    local_props = os.path.join(project_dir, 'local.properties')
    lines = open(local_props).readlines() if os.path.exists(local_props) else []
    lines = [l for l in lines if not l.startswith('sdk.dir=')]
    lines.append(f'sdk.dir={ANDROID_HOME}\n')
    open(local_props, 'w').writelines(lines)

# ---- 8. Gradle 依存解決 ----
# JAVA_TOOL_OPTIONS は Gradle クライアントだけでなく、fork される
# デーモン JVM (自動取得された JDK であっても) にも env 経由で継承される。
# 失敗してもビルド時に解決し直せるので、再試行せず警告だけ出して先へ進む
# (0 以外で終わるとセッションが起動しないことがある)。
def resolve_dependencies(project_dir):
    remaining = SETUP_BUDGET_SEC - (time.monotonic() - STARTED_AT)
    if remaining <= 0:
        print(f'[setup] WARN: 時間の上限に達したため依存解決を省略: {project_dir}', file=sys.stderr)
        return
    env = {**os.environ, 'ANDROID_HOME': ANDROID_HOME, 'JAVA_HOME': JAVA_HOME}
    jto = java_tool_options()
    if jto:
        env['JAVA_TOOL_OPTIONS'] = jto
    try:
        result = subprocess.run(
            ['./gradlew', '--no-daemon', 'dependencies'],
            cwd=project_dir,
            env=env,
            timeout=remaining,
        )
    except subprocess.TimeoutExpired:
        print(f'[setup] WARN: 時間の上限に達したため依存解決を中断: {project_dir}', file=sys.stderr)
        return
    if result.returncode != 0:
        print(f'[setup] WARN: 依存解決に失敗: {project_dir}', file=sys.stderr)

# ---- 検出した全プロジェクトに対して実行 ----
for project_dir in PROJECT_DIRS:
    print(f'[setup] Preparing {project_dir}...')
    stage_gradle_distribution(project_dir)
    write_local_properties(project_dir)
for project_dir in PROJECT_DIRS:
    resolve_dependencies(project_dir)

print(f"[setup] Done. ANDROID_HOME={ANDROID_HOME}")
PYEOF

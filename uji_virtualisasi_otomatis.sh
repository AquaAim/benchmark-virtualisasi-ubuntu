#!/usr/bin/env bash
# ==============================================================================
# SKRIP EKSPERIMEN SKRIPSI: INTERAKTIF DOCKER / LXC / KVM (VERSI REVISI / BRIDGE)
# Judul    : Analisis Komparasi Performa Virtualisasi Docker, LXC, dan KVM
#            Menggunakan Beban Kerja Nginx dan PostgreSQL pada Lingkungan Ubuntu
# Peneliti : Muhammad Daffa' Zuhdi (2311102441034)
#
# Perbaikan utama dari versi awal (v1.0):
#   1. Jaringan setara (bridge langsung, port 80 & 5432) untuk Docker, LXC, KVM
#      tanpa port-forwarding localhost:8081/5431 (docker-proxy/NAT).
#   2. Anti-timpa data lama: folder induk tetap sama, hasil selalu masuk ke
#      subfolder RUN_ID baru dan menolak menimpa/mencampur CSV yang sudah ada.
#   3. Perbaikan parsing pcp-dstat: filter baris numerik (FNR>=8 && NF>=11),
#      konversi RAM KiB -> GiB (/1048576), Disk I/O KiB/s -> MiB/s (/1024),
#      serta pencatatan kontinu (tanpa batas durasi 45 detik yang terlalu mepet).
#   4. Konversi satuan latensi wrk (us/ms/s/m -> ms) dan transfer rate ke MiB/s.
#   5. Shutdown KVM sinkron (polling sampai 'shut off') & polling kesiapan
#      layanan (HTTP 200 & pg_isready) sebelum tes dimulai.
#   6. Warm-up konsisten pada Menu 5 (Uji SEMUA) serta sinkronisasi cache
#      (sudo sync + drop_caches) di setiap repetisi.
#   7. Validasi error wrk/pgbench, audit kesetaraan (ukuran body Nginx, SHA256,
#      versi PostgreSQL, batas CPU/RAM), dan penyimpanan metadata_sistem.txt.
# ==============================================================================

set -u
export LC_ALL=C
umask 022

# ------------------------------------------------------------------------------
# KONFIGURASI UTAMA (dapat di-override lewat environment variable)
# ------------------------------------------------------------------------------
DOCKER_NGINX_NAME="${DOCKER_NGINX_NAME:-nginx-test}"
DOCKER_PG_NAME="${DOCKER_PG_NAME:-postgres-test}"
LXC_NAME="${LXC_NAME:-lxc-node}"
KVM_NAME="${KVM_NAME:-kvm-node}"

# Folder induk (data lama di sini TIDAK PERNAH diubah atau dihapus)
DOCKER_BASE_DIR="${DOCKER_BASE_DIR:-$HOME/dockertestskripsi}"
LXC_BASE_DIR="${LXC_BASE_DIR:-$HOME/lxctestskripsi}"
KVM_BASE_DIR="${KVM_BASE_DIR:-$HOME/kvmtestskripsi}"

# Subfolder khusus sesi uji ulang (di dalam masing-masing folder induk)
RUN_ID="${RUN_ID:-opsi_b_$(date +%Y%m%d_%H%M%S)}"

# Konfigurasi jaringan bridge (akses langsung IP kontainer/VM pada port native)
# Kosongkan *_OVERRIDE agar IP bridge Docker dideteksi otomatis lewat docker inspect.
DOCKER_NGINX_IP_OVERRIDE="${DOCKER_NGINX_IP_OVERRIDE:-}"
DOCKER_PG_IP_OVERRIDE="${DOCKER_PG_IP_OVERRIDE:-}"
LXC_IP_DEFAULT="${LXC_IP_DEFAULT:-10.152.207.9}"
KVM_IP_DEFAULT="${KVM_IP_DEFAULT:-192.168.122.179}"
NGINX_PORT="${NGINX_PORT:-80}"
PG_PORT="${PG_PORT:-5432}"

# Kredensial PostgreSQL (sesuaikan bila password di environment Anda berbeda)
DB_USER="${DB_USER:-postgres}"
DB_PASS="${DB_PASS:-password}"
DB_NAME="${DB_NAME:-benchdb}"

# Parameter benchmark utama
WRK_THREADS="${WRK_THREADS:-4}"
WRK_CONNS="${WRK_CONNS:-100}"
WRK_DURATION="${WRK_DURATION:-30s}"

PGBENCH_CLIENTS="${PGBENCH_CLIENTS:-10}"
PGBENCH_THREADS="${PGBENCH_THREADS:-4}"
PGBENCH_TRANS="${PGBENCH_TRANS:-10000}"

# Parameter pengulangan, warm-up, jeda, dan timeout
REPS="${REPS:-10}"
COOLDOWN_SEC="${COOLDOWN_SEC:-10}"
BETWEEN_WORKLOAD_SEC="${BETWEEN_WORKLOAD_SEC:-5}"

WARMUP_WRK_THREADS="${WARMUP_WRK_THREADS:-2}"
WARMUP_WRK_CONNS="${WARMUP_WRK_CONNS:-20}"
WARMUP_WRK_DURATION="${WARMUP_WRK_DURATION:-10s}"
WARMUP_PG_CLIENTS="${WARMUP_PG_CLIENTS:-4}"
WARMUP_PG_THREADS="${WARMUP_PG_THREADS:-2}"
WARMUP_PG_TRANS="${WARMUP_PG_TRANS:-1000}"

READY_TIMEOUT_CONTAINER="${READY_TIMEOUT_CONTAINER:-30}"
READY_TIMEOUT_KVM="${READY_TIMEOUT_KVM:-60}"
KVM_SHUTDOWN_TIMEOUT="${KVM_SHUTDOWN_TIMEOUT:-60}"
KVM_FORCE_DESTROY_ON_TIMEOUT="${KVM_FORCE_DESTROY_ON_TIMEOUT:-1}"

# Deteksi binary dstat / pcp-dstat
DSTAT_BIN="$(command -v pcp-dstat || command -v dstat || true)"
CURRENT_DSTAT_PID=""

CSV_HEADER="Platform,Tipe_Workload,Repetisi,Target_Endpoint,Throughput_ReqSec,Latensi_ms,TPS,PG_Failed_Tx,Durasi_Detik,Disk_Read_MiBs,Disk_Write_MiBs,Avg_CPU_Pct,Avg_RAM_Used_GiB,Avg_RAM_Buf_GiB,Avg_RAM_Cach_GiB,Avg_RAM_Total_GiB,Dstat_Rows,Wrk_Bytes_Per_Req,Wrk_Transfer_MiBs"

# ------------------------------------------------------------------------------
# UTILITAS UMUM & PEMBERSIHAN PROSES
# ------------------------------------------------------------------------------
sanitize_run_id() {
  local raw="$1"
  raw="$(echo "$raw" | tr ' ' '_' | tr -cd 'A-Za-z0-9._-')"
  # Cegah path traversal atau nama kosong
  if [ -z "$raw" ] || [ "$raw" = "." ] || [ "$raw" = ".." ]; then
    echo ""
  else
    echo "$raw"
  fi
}

update_run_dirs() {
  DOCKER_DIR="$DOCKER_BASE_DIR/$RUN_ID"
  LXC_DIR="$LXC_BASE_DIR/$RUN_ID"
  KVM_DIR="$KVM_BASE_DIR/$RUN_ID"
}

get_platform_dir() {
  local key="$1"
  case "$key" in
    docker) echo "$DOCKER_DIR" ;;
    lxc)    echo "$LXC_DIR" ;;
    kvm)    echo "$KVM_DIR" ;;
  esac
}

stop_dstat_clean() {
  if [ -n "$CURRENT_DSTAT_PID" ] && kill -0 "$CURRENT_DSTAT_PID" 2>/dev/null; then
    kill -INT "$CURRENT_DSTAT_PID" 2>/dev/null || true
    local waited=0
    while kill -0 "$CURRENT_DSTAT_PID" 2>/dev/null && [ "$waited" -lt 20 ]; do
      sleep 0.1
      waited=$((waited + 1))
    done
    if kill -0 "$CURRENT_DSTAT_PID" 2>/dev/null; then
      kill -TERM "$CURRENT_DSTAT_PID" 2>/dev/null || true
    fi
    wait "$CURRENT_DSTAT_PID" 2>/dev/null || true
    sleep 0.5
  fi
  CURRENT_DSTAT_PID=""
}

cleanup_on_exit() {
  stop_dstat_clean
}
on_interrupt() {
  echo -e "\n[INFO] Dihentikan oleh pengguna. Membersihkan proses dstat..."
  stop_dstat_clean
  exit 130
}
trap on_interrupt INT TERM
trap cleanup_on_exit EXIT

check_dependencies() {
  local missing=0
  local cmd
  for cmd in awk curl wrk pgbench docker lxc virsh sha256sum date; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
      echo "[ERROR] Perintah wajib tidak ditemukan: $cmd"
      missing=1
    fi
  done
  if [ -z "$DSTAT_BIN" ]; then
    echo "[ERROR] Utilitas pcp-dstat atau dstat tidak ditemukan."
    missing=1
  fi
  if [ "$missing" -ne 0 ]; then
    echo "Pasang dependensi yang kurang sebelum menjalankan pengujian."
    return 1
  fi
  return 0
}

# ------------------------------------------------------------------------------
# PROTEKSI ANTI-TIMPA DATA LAMA & INISIALISASI FOLDER RUN
# ------------------------------------------------------------------------------
dir_has_existing_data() {
  local dir="$1"
  local key="$2"
  local csv="$dir/ringkasan_hasil_${key}.csv"
  local raw="$dir/detail_raw_${key}.txt"

  if [ -f "$csv" ] && [ "$(wc -l < "$csv" | tr -d ' ')" -gt 1 ]; then
    return 0
  fi
  if [ -s "$raw" ]; then
    return 0
  fi
  if compgen -G "$dir/dstat_${key}_*.csv" >/dev/null 2>&1; then
    return 0
  fi
  return 1
}

ensure_safe_run_dirs() {
  local keys=("$@")
  local conflict=0
  local k dir

  update_run_dirs
  for k in "${keys[@]}"; do
    dir="$(get_platform_dir "$k")"
    if dir_has_existing_data "$dir" "$k"; then
      echo "[PERINGATAN] Data hasil sebelumnya terdeteksi di: $dir"
      conflict=1
    fi
  done

  if [ "$conflict" -eq 1 ]; then
    echo ""
    echo "Untuk menjaga agar data lama tidak tertimpa atau tercampur:"
    echo "  [B] Buat RUN_ID baru otomatis (direkomendasikan)"
    echo "  [K] Batalkan pengujian"
    read -r -p "Pilih [B/K] (default B): " ans
    ans="${ans:-B}"
    case "$ans" in
      [Bb])
        local base_new="opsi_b_$(date +%Y%m%d_%H%M%S)"
        local candidate="$base_new"
        local seq=2
        while [ -e "$DOCKER_BASE_DIR/$candidate" ] || [ -e "$LXC_BASE_DIR/$candidate" ] || [ -e "$KVM_BASE_DIR/$candidate" ]; do
          candidate="${base_new}_${seq}"
          seq=$((seq + 1))
        done
        RUN_ID="$candidate"
        update_run_dirs
        echo "[INFO] Menggunakan subfolder RUN_ID baru: $RUN_ID"
        ;;
      *)
        echo "[INFO] Pengujian dibatalkan. Tidak ada file yang diubah."
        return 1
        ;;
    esac
  fi

  for k in "${keys[@]}"; do
    dir="$(get_platform_dir "$k")"
    mkdir -p "$dir"
    local csv="$dir/ringkasan_hasil_${k}.csv"
    if [ ! -f "$csv" ]; then
      echo "$CSV_HEADER" > "$csv"
    fi
  done
  return 0
}

# ------------------------------------------------------------------------------
# KONTROL LIFECYCLE PLATFORM (SINKRON & POLLING KESIAPAN)
# ------------------------------------------------------------------------------
clean_host_cache() {
  sudo sync
  echo 3 | sudo tee /proc/sys/vm/drop_caches > /dev/null
  sleep 3
}

stop_docker_sync() {
  docker stop "$DOCKER_NGINX_NAME" "$DOCKER_PG_NAME" > /dev/null 2>&1 || true
  local elapsed=0
  while [ "$elapsed" -lt 30 ]; do
    local r1 r2
    r1="$(docker inspect -f '{{.State.Running}}' "$DOCKER_NGINX_NAME" 2>/dev/null || echo false)"
    r2="$(docker inspect -f '{{.State.Running}}' "$DOCKER_PG_NAME" 2>/dev/null || echo false)"
    if [ "$r1" != "true" ] && [ "$r2" != "true" ]; then
      return 0
    fi
    sleep 1
    elapsed=$((elapsed + 1))
  done
  echo "[PERINGATAN] Timeout menunggu kontainer Docker berhenti."
  return 1
}

stop_lxc_sync() {
  local state
  state="$(lxc list "^${LXC_NAME}$" --format csv -c s 2>/dev/null | tr -d '\r' | xargs)"
  if [ -z "$state" ] || [ "$state" = "STOPPED" ]; then
    return 0
  fi
  lxc stop "$LXC_NAME" > /dev/null 2>&1 || true
  local elapsed=0
  while [ "$elapsed" -lt 45 ]; do
    state="$(lxc list "^${LXC_NAME}$" --format csv -c s 2>/dev/null | tr -d '\r' | xargs)"
    if [ -z "$state" ] || [ "$state" = "STOPPED" ]; then
      return 0
    fi
    sleep 1
    elapsed=$((elapsed + 1))
  done
  echo "[PERINGATAN] Timeout menunggu LXC ($LXC_NAME) berhenti."
  return 1
}

get_kvm_state() {
  sudo virsh domstate "$KVM_NAME" 2>/dev/null | tr -d '\r' | xargs
}

stop_kvm_sync() {
  local state
  state="$(get_kvm_state)"
  if [ -z "$state" ] || [ "$state" = "shut off" ]; then
    return 0
  fi

  sudo virsh shutdown "$KVM_NAME" > /dev/null 2>&1 || true
  local elapsed=0
  while [ "$elapsed" -lt "$KVM_SHUTDOWN_TIMEOUT" ]; do
    state="$(get_kvm_state)"
    if [ -z "$state" ] || [ "$state" = "shut off" ]; then
      return 0
    fi
    sleep 1
    elapsed=$((elapsed + 1))
  done

  if [ "$KVM_FORCE_DESTROY_ON_TIMEOUT" -eq 1 ]; then
    echo "[PERINGATAN] Shutdown ACPI KVM ($KVM_NAME) melewati ${KVM_SHUTDOWN_TIMEOUT}s, menjalankan virsh destroy..."
    sudo virsh destroy "$KVM_NAME" > /dev/null 2>&1 || true
    sleep 2
    state="$(get_kvm_state)"
    if [ "$state" = "shut off" ]; then
      return 0
    fi
  fi
  echo "[ERROR] KVM ($KVM_NAME) gagal berhenti (state: $state)."
  return 1
}

stop_all_platforms() {
  echo "[INFO] Menghentikan seluruh platform untuk isolasi..."
  stop_docker_sync
  stop_lxc_sync
  stop_kvm_sync
}

# ------------------------------------------------------------------------------
# RESOLUSI IP BRIDGE & POLLING KESIAPAN LAYANAN
# ------------------------------------------------------------------------------
build_http_url() {
  local ip="$1"
  local port="$2"
  if [ "$port" = "80" ]; then
    echo "http://${ip}/"
  else
    echo "http://${ip}:${port}/"
  fi
}

get_docker_container_ip() {
  local cname="$1"
  docker inspect -f '{{range .NetworkSettings.Networks}}{{if .IPAddress}}{{.IPAddress}}{{"\n"}}{{end}}{{end}}' "$cname" 2>/dev/null | head -n 1 | tr -d '\r' | xargs
}

get_docker_network_mode() {
  local cname="$1"
  docker inspect -f '{{.HostConfig.NetworkMode}}' "$cname" 2>/dev/null | tr -d '\r' | xargs
}

resolve_docker_ips() {
  local ip_nginx="$DOCKER_NGINX_IP_OVERRIDE"
  local ip_pg="$DOCKER_PG_IP_OVERRIDE"
  local elapsed=0

  while [ -z "$ip_nginx" ] && [ "$elapsed" -lt 15 ]; do
    ip_nginx="$(get_docker_container_ip "$DOCKER_NGINX_NAME")"
    [ -n "$ip_nginx" ] && break
    sleep 1
    elapsed=$((elapsed + 1))
  done

  elapsed=0
  while [ -z "$ip_pg" ] && [ "$elapsed" -lt 15 ]; do
    ip_pg="$(get_docker_container_ip "$DOCKER_PG_NAME")"
    [ -n "$ip_pg" ] && break
    sleep 1
    elapsed=$((elapsed + 1))
  done

  DOCKER_NGINX_IP="$ip_nginx"
  DOCKER_PG_IP="$ip_pg"

  if [ -z "$DOCKER_NGINX_IP" ] || [ -z "$DOCKER_PG_IP" ]; then
    echo "[ERROR] Gagal mendapatkan IP bridge Docker (nginx='$DOCKER_NGINX_IP', pg='$DOCKER_PG_IP')."
    echo "        Pastikan kontainer berjalan pada mode bridge (bukan '--network host')."
    return 1
  fi
  if [ "$DOCKER_NGINX_IP" = "127.0.0.1" ] || [ "$DOCKER_PG_IP" = "127.0.0.1" ]; then
    echo "[ERROR] IP Docker terdeteksi loopback (127.0.0.1), bukan IP bridge."
    return 1
  fi
  return 0
}

resolve_lxc_ip() {
  local ip=""
  local elapsed=0
  while [ "$elapsed" -lt 20 ]; do
    ip="$(lxc list "^${LXC_NAME}$" --format csv -c 4 2>/dev/null | tr -d '\r' | grep -Eo '([0-9]{1,3}\.){3}[0-9]{1,3}' | head -n 1)"
    [ -n "$ip" ] && break
    sleep 1
    elapsed=$((elapsed + 1))
  done
  LXC_IP="${ip:-$LXC_IP_DEFAULT}"
  if [ -z "$LXC_IP" ]; then
    echo "[ERROR] Gagal mendapatkan IP bridge LXC ($LXC_NAME)."
    return 1
  fi
  return 0
}

resolve_kvm_ip() {
  local ip=""
  local elapsed=0
  while [ "$elapsed" -lt 30 ]; do
    ip="$(sudo virsh domifaddr "$KVM_NAME" 2>/dev/null | awk '/ipv4/{print $4}' | cut -d'/' -f1 | head -n 1)"
    [ -n "$ip" ] && break
    ip="$(sudo virsh domifaddr "$KVM_NAME" --source agent 2>/dev/null | awk '/ipv4/ && $4 !~ /^127\./{print $4}' | cut -d'/' -f1 | head -n 1)"
    [ -n "$ip" ] && break
    sleep 1
    elapsed=$((elapsed + 1))
  done
  KVM_IP="${ip:-$KVM_IP_DEFAULT}"
  if [ -z "$KVM_IP" ]; then
    echo "[ERROR] Gagal mendapatkan IP bridge KVM ($KVM_NAME)."
    return 1
  fi
  return 0
}

wait_http_ready() {
  local url="$1"
  local timeout="$2"
  local elapsed=0
  while [ "$elapsed" -lt "$timeout" ]; do
    local code
    code="$(curl -s -o /dev/null -w "%{http_code}" --max-time 2 "$url" 2>/dev/null || echo 000)"
    if [ "$code" = "200" ]; then
      return 0
    fi
    sleep 1
    elapsed=$((elapsed + 1))
  done
  echo "[ERROR] Nginx belum siap merespons HTTP 200 di $url setelah ${timeout}s."
  return 1
}

wait_pg_ready() {
  local host="$1"
  local port="$2"
  local timeout="$3"
  local elapsed=0
  while [ "$elapsed" -lt "$timeout" ]; do
    if command -v pg_isready >/dev/null 2>&1; then
      if pg_isready -h "$host" -p "$port" -U "$DB_USER" -d "$DB_NAME" -t 2 >/dev/null 2>&1; then
        return 0
      fi
    elif command -v psql >/dev/null 2>&1; then
      if PGPASSWORD="$DB_PASS" psql -h "$host" -p "$port" -U "$DB_USER" -d "$DB_NAME" -c "SELECT 1;" >/dev/null 2>&1; then
        return 0
      fi
    else
      if timeout 2 bash -c "</dev/tcp/$host/$port" >/dev/null 2>&1; then
        return 0
      fi
    fi
    sleep 1
    elapsed=$((elapsed + 1))
  done
  echo "[ERROR] PostgreSQL belum siap di ${host}:${port} setelah ${timeout}s."
  return 1
}

start_platform_ready() {
  local key="$1"
  case "$key" in
    docker)
      docker start "$DOCKER_NGINX_NAME" "$DOCKER_PG_NAME" > /dev/null 2>&1 || {
        echo "[ERROR] Gagal menjalankan kontainer Docker ($DOCKER_NGINX_NAME, $DOCKER_PG_NAME)."
        return 1
      }
      resolve_docker_ips || return 1
      ACTIVE_NGINX_IP="$DOCKER_NGINX_IP"
      ACTIVE_PG_IP="$DOCKER_PG_IP"
      wait_http_ready "$(build_http_url "$ACTIVE_NGINX_IP" "$NGINX_PORT")" "$READY_TIMEOUT_CONTAINER" || return 1
      wait_pg_ready "$ACTIVE_PG_IP" "$PG_PORT" "$READY_TIMEOUT_CONTAINER" || return 1
      ;;
    lxc)
      lxc start "$LXC_NAME" > /dev/null 2>&1 || true
      resolve_lxc_ip || return 1
      ACTIVE_NGINX_IP="$LXC_IP"
      ACTIVE_PG_IP="$LXC_IP"
      wait_http_ready "$(build_http_url "$ACTIVE_NGINX_IP" "$NGINX_PORT")" "$READY_TIMEOUT_CONTAINER" || return 1
      wait_pg_ready "$ACTIVE_PG_IP" "$PG_PORT" "$READY_TIMEOUT_CONTAINER" || return 1
      ;;
    kvm)
      sudo virsh start "$KVM_NAME" > /dev/null 2>&1 || true
      resolve_kvm_ip || return 1
      ACTIVE_NGINX_IP="$KVM_IP"
      ACTIVE_PG_IP="$KVM_IP"
      wait_http_ready "$(build_http_url "$ACTIVE_NGINX_IP" "$NGINX_PORT")" "$READY_TIMEOUT_KVM" || return 1
      wait_pg_ready "$ACTIVE_PG_IP" "$PG_PORT" "$READY_TIMEOUT_KVM" || return 1
      ;;
  esac
  return 0
}

stop_platform_single() {
  local key="$1"
  case "$key" in
    docker) stop_docker_sync ;;
    lxc)    stop_lxc_sync ;;
    kvm)    stop_kvm_sync ;;
  esac
}

# ------------------------------------------------------------------------------
# PARSING & KONVERSI METRIK (WRK, PGBENCH, PCP-DSTAT)
# ------------------------------------------------------------------------------
convert_to_ms() {
  local raw="$1"
  awk -v s="$raw" 'BEGIN {
    gsub(/\r/, "", s)
    if (s ~ /us$/) { sub(/us$/, "", s); printf "%.4f", s / 1000 }
    else if (s ~ /ms$/) { sub(/ms$/, "", s); printf "%.4f", s + 0 }
    else if (s ~ /s$/) { sub(/s$/, "", s); printf "%.4f", s * 1000 }
    else if (s ~ /m$/) { sub(/m$/, "", s); printf "%.4f", s * 60000 }
    else if (s ~ /^[0-9]+(\.[0-9]+)?$/) { printf "%.4f", s + 0 }
    else { print "ERR" }
  }'
}

convert_rate_to_mibs() {
  local raw="$1"
  awk -v s="$raw" 'BEGIN {
    gsub(/\r/, "", s)
    if (s ~ /GB$/) { sub(/GB$/, "", s); printf "%.4f", (s + 0) * 1024 }
    else if (s ~ /MB$/) { sub(/MB$/, "", s); printf "%.4f", s + 0 }
    else if (s ~ /KB$/) { sub(/KB$/, "", s); printf "%.4f", (s + 0) / 1024 }
    else if (s ~ /B$/) { sub(/B$/, "", s); printf "%.4f", (s + 0) / 1048576 }
    else if (s ~ /^[0-9]+(\.[0-9]+)?$/) { printf "%.4f", s + 0 }
    else { print "ERR" }
  }'
}

convert_bytes_raw() {
  local raw="$1"
  awk -v s="$raw" 'BEGIN {
    gsub(/\r/, "", s)
    if (s ~ /GB$/) { sub(/GB$/, "", s); printf "%.2f", (s + 0) * 1073741824 }
    else if (s ~ /MB$/) { sub(/MB$/, "", s); printf "%.2f", (s + 0) * 1048576 }
    else if (s ~ /KB$/) { sub(/KB$/, "", s); printf "%.2f", (s + 0) * 1024 }
    else if (s ~ /B$/) { sub(/B$/, "", s); printf "%.2f", s + 0 }
    else { print "0" }
  }'
}

# Parsing pcp-dstat CSV (-cdm, 11 kolom: usr,sys,idl,wai,stl,read,writ,used,free,buf,cach)
# Satuan mentah pcp-dstat 7.1.1: read/writ dalam KiB/s -> /1024 = MiB/s
#                                used/buf/cach dalam KiB -> /1048576 = GiB
parse_dstat_csv() {
  local csv_file="$1"
  awk -F',' '
    {
      gsub(/\r/, "")
      gsub(/"/, "")
    }
    FNR>=8 && NF>=11 && $1 ~ /^[0-9]+(\.[0-9]+)?$/ {
      cpu  += $1 + $2
      read += $6 / 1024
      writ += $7 / 1024
      used += $8 / 1048576
      buf  += $10 / 1048576
      cach += $11 / 1048576
      tot  += ($8 + $10 + $11) / 1048576
      n++
    }
    END {
      if (n > 0) {
        printf "%.4f %.4f %.4f %.4f %.4f %.4f %.4f %d\n",
          cpu/n, read/n, writ/n, used/n, buf/n, cach/n, tot/n, n
      } else {
        print "0 0 0 0 0 0 0 0"
      }
    }
  ' "$csv_file"
}

start_dstat() {
  local csv_file="$1"
  rm -f "$csv_file"
  "$DSTAT_BIN" -cdm --output "$csv_file" 1 > /dev/null 2>&1 &
  CURRENT_DSTAT_PID=$!

  local waited=0
  while [ ! -s "$csv_file" ] && [ "$waited" -lt 30 ]; do
    if ! kill -0 "$CURRENT_DSTAT_PID" 2>/dev/null; then
      echo "[ERROR] Proses dstat berhenti mendadak."
      CURRENT_DSTAT_PID=""
      return 1
    fi
    sleep 0.1
    waited=$((waited + 1))
  done
  return 0
}

# ------------------------------------------------------------------------------
# AUDIT KESETARAAN & METADATA SISTEM
# ------------------------------------------------------------------------------
probe_http_details() {
  local url="$1"
  local tmp_body
  tmp_body="$(mktemp)"
  local meta
  meta="$(curl -sS -D - -o /dev/null --max-time 5 -w '\n__CODE__:%{http_code}\n__SIZE__:%{size_download}' "$url" 2>/dev/null || true)"
  curl -sS --max-time 5 "$url" > "$tmp_body" 2>/dev/null || true
  PROBE_HTTP_CODE="$(echo "$meta" | awk -F':' '/^__CODE__:/{print $2}' | tr -d '\r' | xargs)"
  PROBE_HTTP_SIZE="$(echo "$meta" | awk -F':' '/^__SIZE__:/{print $2}' | tr -d '\r' | xargs)"
  PROBE_NGINX_SERVER="$(echo "$meta" | awk 'BEGIN{IGNORECASE=1} /^Server:/{sub(/^Server:[[:space:]]*/, ""); print; exit}' | tr -d '\r')"
  if [ -s "$tmp_body" ]; then
    PROBE_HTTP_SHA="$(sha256sum "$tmp_body" | awk '{print $1}')"
  else
    PROBE_HTTP_SHA="EMPTY"
  fi
  rm -f "$tmp_body"
}

probe_pg_version() {
  local host="$1"
  local port="$2"
  if command -v psql >/dev/null 2>&1; then
    PGPASSWORD="$DB_PASS" psql -h "$host" -p "$port" -U "$DB_USER" -d "$DB_NAME" -tAc "SELECT version();" 2>/dev/null | head -n 1 | tr -d '\r'
  else
    PGPASSWORD="$DB_PASS" pgbench -h "$host" -p "$port" -U "$DB_USER" -c 1 -j 1 -t 1 "$DB_NAME" 2>&1 | awk '/^pgbench \(/{print; exit}' | tr -d '\r'
  fi
}

write_metadata_file() {
  local key="$1"
  local dir="$2"
  local meta_file="$dir/metadata_sistem.txt"

  {
    echo "================================================================"
    echo "METADATA EKSPERIMEN - RUN_ID: $RUN_ID"
    echo "Platform Key : $key"
    echo "Waktu Catat  : $(date '+%Y-%m-%d %H:%M:%S %Z')"
    echo "================================================================"
    echo "Host         : $(hostname)"
    if command -v lsb_release >/dev/null 2>&1; then
      echo "OS Host      : $(lsb_release -ds)"
    fi
    echo "Kernel       : $(uname -r)"
    echo "CPU Host     : $(awk -F': ' '/model name/{print $2; exit}' /proc/cpuinfo) ($(nproc) core/thread)"
    echo "RAM Host     : $(free -h | awk '/^Mem:/{print $2}')"
    echo ""
    echo "--- Versi Instrumen ---"
    echo "Docker       : $(docker --version 2>/dev/null || echo 'N/A')"
    echo "LXC          : $(lxc --version 2>/dev/null || echo 'N/A')"
    echo "Libvirt/Virsh: $(virsh --version 2>/dev/null || echo 'N/A')"
    echo "QEMU         : $(qemu-system-x86_64 --version 2>/dev/null | head -n 1 || echo 'N/A')"
    echo "wrk          : $(wrk --version 2>&1 | head -n 1 || echo 'N/A')"
    echo "pgbench      : $(pgbench --version 2>/dev/null || echo 'N/A')"
    echo "dstat        : $DSTAT_BIN ($("$DSTAT_BIN" --version 2>&1 | head -n 1 || echo 'N/A'))"
    echo ""
    echo "--- Parameter Benchmark ---"
    echo "WRK          : -t${WRK_THREADS} -c${WRK_CONNS} -d${WRK_DURATION}"
    echo "PGBENCH      : -c${PGBENCH_CLIENTS} -j${PGBENCH_THREADS} -t${PGBENCH_TRANS} (DB=$DB_NAME)"
    echo "REPS         : $REPS | BetweenWorkload=${BETWEEN_WORKLOAD_SEC}s | Cooldown=${COOLDOWN_SEC}s"
    echo "Warm-up      : wrk -t${WARMUP_WRK_THREADS} -c${WARMUP_WRK_CONNS} -d${WARMUP_WRK_DURATION} | pgbench -c${WARMUP_PG_CLIENTS} -j${WARMUP_PG_THREADS} -t${WARMUP_PG_TRANS}"
    echo ""
    echo "--- Target Jaringan & Konfigurasi Platform ($key) ---"
    echo "Nginx Target : $(build_http_url "$ACTIVE_NGINX_IP" "$NGINX_PORT")"
    echo "PG Target    : ${ACTIVE_PG_IP}:${PG_PORT}"
    probe_http_details "$(build_http_url "$ACTIVE_NGINX_IP" "$NGINX_PORT")"
    echo "HTTP Status  : ${PROBE_HTTP_CODE:-N/A}"
    echo "HTTP Size    : ${PROBE_HTTP_SIZE:-N/A} bytes"
    echo "HTTP SHA256  : ${PROBE_HTTP_SHA:-N/A}"
    echo "Nginx Server : ${PROBE_NGINX_SERVER:-N/A}"
    echo "PG Version   : $(probe_pg_version "$ACTIVE_PG_IP" "$PG_PORT")"
    echo ""
    case "$key" in
      docker)
        echo "Docker Nginx NetworkMode : $(get_docker_network_mode "$DOCKER_NGINX_NAME")"
        echo "Docker PG    NetworkMode : $(get_docker_network_mode "$DOCKER_PG_NAME")"
        echo "Docker Nginx Limits      : $(docker inspect -f 'NanoCpus={{.HostConfig.NanoCpus}} Memory={{.HostConfig.Memory}}' "$DOCKER_NGINX_NAME" 2>/dev/null)"
        echo "Docker PG    Limits      : $(docker inspect -f 'NanoCpus={{.HostConfig.NanoCpus}} Memory={{.HostConfig.Memory}}' "$DOCKER_PG_NAME" 2>/dev/null)"
        echo "Docker PG    Mounts      : $(docker inspect -f '{{range .Mounts}}{{.Type}}:{{.Source}}->{{.Destination}} {{end}}' "$DOCKER_PG_NAME" 2>/dev/null)"
        echo "Docker PG    Image       : $(docker inspect -f '{{.Config.Image}}' "$DOCKER_PG_NAME" 2>/dev/null)"
        ;;
      lxc)
        echo "LXC limits.cpu    : $(lxc config get "$LXC_NAME" limits.cpu 2>/dev/null || echo '(tidak dibatasi)')"
        echo "LXC limits.memory : $(lxc config get "$LXC_NAME" limits.memory 2>/dev/null || echo '(tidak dibatasi)')"
        echo "LXC Network       : $(lxc list "^${LXC_NAME}$" --format csv -c n4 2>/dev/null)"
        ;;
      kvm)
        sudo virsh dominfo "$KVM_NAME" 2>/dev/null | grep -E 'CPU\(s\)|Max memory|Used memory'
        sudo virsh domiflist "$KVM_NAME" 2>/dev/null
        ;;
    esac
  } > "$meta_file"
}

# ------------------------------------------------------------------------------
# FUNGSI DRY RUN / SANITY CHECK & AUDIT KESETARAAN
# ------------------------------------------------------------------------------
run_sanity_check() {
  echo "================================================================"
  echo "   DRY RUN / SANITY CHECK & AUDIT KESETARAAN (BRIDGE MODE)      "
  echo "================================================================"
  echo "RUN_ID saat ini : $RUN_ID"
  echo "Binary dstat    : $DSTAT_BIN"

  # 0. Cek format header pcp-dstat
  local tmp_dstat
  tmp_dstat="$(mktemp /tmp/dstat_check_XXXXXX.csv)"
  echo -e "\n[0/3] Memeriksa header keluaran pcp-dstat..."
  timeout 5 "$DSTAT_BIN" -cdm --output "$tmp_dstat" 1 1 > /dev/null 2>&1 || true
  if [ -s "$tmp_dstat" ]; then
    echo "  -> Cuplikan header (baris 5-7) — pastikan satuan sesuai (KiB / KiB/s):"
    sed -n '5,7p' "$tmp_dstat" | sed 's/^/     /'
    if grep -qi 'read' "$tmp_dstat" && grep -qi 'used' "$tmp_dstat"; then
      echo "  -> Struktur kolom (-cdm): [OK]"
    else
      echo "  -> [PERINGATAN] Header dstat tidak sesuai pola standar (-cdm)!"
    fi
  else
    echo "  -> [ERROR] Gagal membuat contoh output dstat."
  fi
  rm -f "$tmp_dstat"

  local sizes=() shas=() pg_vers=()
  local idx=1
  local key label
  for key in docker lxc kvm; do
    case "$key" in
      docker) label="DOCKER" ;;
      lxc)    label="LXC" ;;
      kvm)    label="KVM" ;;
    esac

    echo -e "\n[$idx/3] Memeriksa Lingkungan $label..."
    stop_all_platforms
    if ! start_platform_ready "$key"; then
      echo "  -> [ERROR] Platform $label gagal dijalankan atau belum siap."
      sizes+=("ERR")
      shas+=("ERR")
      pg_vers+=("ERR")
      stop_platform_single "$key"
      idx=$((idx + 1))
      continue
    fi

    local url
    url="$(build_http_url "$ACTIVE_NGINX_IP" "$NGINX_PORT")"
    probe_http_details "$url"
    echo "  -> Endpoint Nginx   : $url (HTTP ${PROBE_HTTP_CODE:-ERR}, ${PROBE_HTTP_SIZE:-0} bytes)"
    echo "  -> Server / SHA256  : ${PROBE_NGINX_SERVER:-N/A} | ${PROBE_HTTP_SHA:0:16}..."
    sizes+=("${PROBE_HTTP_SIZE:-ERR}")
    shas+=("${PROBE_HTTP_SHA:-ERR}")

    if [ "$key" = "docker" ]; then
      local nm_n nm_p
      nm_n="$(get_docker_network_mode "$DOCKER_NGINX_NAME")"
      nm_p="$(get_docker_network_mode "$DOCKER_PG_NAME")"
      echo "  -> Docker NetMode   : nginx=$nm_n ($DOCKER_NGINX_IP), pg=$nm_p ($DOCKER_PG_IP)"
      echo "  -> Docker Limits    : nginx=$(docker inspect -f 'cpu={{.HostConfig.NanoCpus}} mem={{.HostConfig.Memory}}' "$DOCKER_NGINX_NAME" 2>/dev/null)"
      echo "                        pg=$(docker inspect -f 'cpu={{.HostConfig.NanoCpus}} mem={{.HostConfig.Memory}}' "$DOCKER_PG_NAME" 2>/dev/null)"
      echo "  -> Docker PG Mounts : $(docker inspect -f '{{range .Mounts}}{{.Type}}:{{.Source}}->{{.Destination}} {{end}}' "$DOCKER_PG_NAME" 2>/dev/null)"
    elif [ "$key" = "lxc" ]; then
      echo "  -> LXC Limits       : cpu=$(lxc config get "$LXC_NAME" limits.cpu 2>/dev/null || echo 'unlimited') mem=$(lxc config get "$LXC_NAME" limits.memory 2>/dev/null || echo 'unlimited')"
    elif [ "$key" = "kvm" ]; then
      echo "  -> KVM Spec         : $(sudo virsh dominfo "$KVM_NAME" 2>/dev/null | grep -E 'CPU\(s\)|Max memory' | xargs)"
    fi

    local pg_ver
    pg_ver="$(probe_pg_version "$ACTIVE_PG_IP" "$PG_PORT")"
    echo "  -> Endpoint PG      : ${ACTIVE_PG_IP}:${PG_PORT}"
    echo "  -> Versi PG Server  : ${pg_ver:-N/A}"
    pg_vers+=("${pg_ver:-ERR}")

    echo -n "  -> Tes pgbench mini : "
    local pgb_chk pgb_rc
    pgb_chk="$(PGPASSWORD="$DB_PASS" pgbench -h "$ACTIVE_PG_IP" -p "$PG_PORT" -U "$DB_USER" -c 2 -j 2 -t 100 "$DB_NAME" 2>&1)"
    pgb_rc=$?
    if [ "$pgb_rc" -eq 0 ] && echo "$pgb_chk" | grep -q "^tps = "; then
      echo "[OK] $(echo "$pgb_chk" | awk '/^tps = /{print "tps=" $3; exit}')"
    else
      echo "[ERROR] pgbench gagal! Pastikan inisialisasi 'pgbench -i -s 50 $DB_NAME' & izin pg_hba.conf subnet bridge."
      echo "     Detail: $(echo "$pgb_chk" | tail -n 3)"
    fi

    stop_platform_single "$key"
    idx=$((idx + 1))
  done

  echo -e "\n----------------------------------------------------------------"
  echo "RINGKASAN AUDIT KESETARAAN (Docker | LXC | KVM)"
  echo "----------------------------------------------------------------"
  echo "  Ukuran HTTP index.html : ${sizes[0]} | ${sizes[1]} | ${sizes[2]} bytes"
  if [ "${sizes[0]}" = "${sizes[1]}" ] && [ "${sizes[1]}" = "${sizes[2]}" ] && [ "${shas[0]}" = "${shas[1]}" ] && [ "${shas[1]}" = "${shas[2]}" ] && [ "${sizes[0]}" != "ERR" ]; then
    echo "  Status konten Nginx    : [OK] Identik 100% (ukuran & SHA256 sama)"
  else
    echo "  Status konten Nginx    : [PERINGATAN] Berbeda! Samakan index.html di ketiga platform sebelum uji ulang."
  fi
  echo "  PostgreSQL Docker      : ${pg_vers[0]}"
  echo "  PostgreSQL LXC         : ${pg_vers[1]}"
  echo "  PostgreSQL KVM         : ${pg_vers[2]}"
  echo "----------------------------------------------------------------"
  read -r -p "Tekan [Enter] untuk kembali ke menu utama..."
}

# ------------------------------------------------------------------------------
# FUNGSI WARM-UP & EKSEKUSI BENCHMARK TERPADU
# ------------------------------------------------------------------------------
run_warmup() {
  local key="$1"
  local label="$2"
  echo -e "\n[WARM-UP] Pemanasan platform $label..."
  stop_all_platforms
  clean_host_cache

  if ! start_platform_ready "$key"; then
    echo "[ERROR] Warm-up $label gagal karena platform tidak siap."
    stop_platform_single "$key"
    return 1
  fi

  local url
  url="$(build_http_url "$ACTIVE_NGINX_IP" "$NGINX_PORT")"
  echo "  -> Warm-up Nginx ($url)..."
  wrk -t"$WARMUP_WRK_THREADS" -c"$WARMUP_WRK_CONNS" -d"$WARMUP_WRK_DURATION" "$url" > /dev/null 2>&1 || true
  echo "  -> Warm-up PostgreSQL (${ACTIVE_PG_IP}:${PG_PORT})..."
  PGPASSWORD="$DB_PASS" pgbench -h "$ACTIVE_PG_IP" -p "$PG_PORT" -U "$DB_USER" \
    -c "$WARMUP_PG_CLIENTS" -j "$WARMUP_PG_THREADS" -t "$WARMUP_PG_TRANS" "$DB_NAME" > /dev/null 2>&1 || true

  # Simpan metadata sistem setelah layanan berjalan & terdeteksi
  local out_dir
  out_dir="$(get_platform_dir "$key")"
  write_metadata_file "$key" "$out_dir"

  stop_platform_single "$key"
  sleep 5
  return 0
}

execute_platform_rep() {
  local label="$1"
  local key="$2"
  local rep="$3"

  local out_dir csv_out log_raw
  out_dir="$(get_platform_dir "$key")"
  csv_out="$out_dir/ringkasan_hasil_${key}.csv"
  log_raw="$out_dir/detail_raw_${key}.txt"

  echo -e "\n[$label - Repetisi $rep/$REPS] Isolasi & pembersihan cache..." | tee -a "$log_raw"
  echo "Timestamp_Mulai: $(date '+%Y-%m-%d %H:%M:%S %Z')" >> "$log_raw"
  stop_all_platforms
  clean_host_cache

  if ! start_platform_ready "$key"; then
    echo "[ERROR] [$label Rep $rep] Platform gagal siap, repetisi dilewati." | tee -a "$log_raw"
    stop_platform_single "$key"
    return 1
  fi

  local nginx_url pg_endpoint
  nginx_url="$(build_http_url "$ACTIVE_NGINX_IP" "$NGINX_PORT")"
  pg_endpoint="${ACTIVE_PG_IP}:${PG_PORT}"
  local rep_failed=0

  # --- 1. NGINX (STATELESS) ---
  echo "[$label - Rep $rep] Testing Nginx (Stateless) -> $nginx_url" | tee -a "$log_raw"
  local dstat_nginx="$out_dir/dstat_${key}_nginx_rep${rep}.csv"
  if start_dstat "$dstat_nginx"; then
    local t0 t1 dur_nginx wrk_out wrk_rc
    t0="$(date +%s.%N)"
    wrk_out="$(wrk -t"$WRK_THREADS" -c"$WRK_CONNS" -d"$WRK_DURATION" "$nginx_url" 2>&1)"
    wrk_rc=$?
    t1="$(date +%s.%N)"
    stop_dstat_clean
    dur_nginx="$(awk -v a="$t0" -v b="$t1" 'BEGIN{printf "%.2f", b - a}')"

    {
      echo "----- [$label | Nginx | Rep $rep | $nginx_url | dur=${dur_nginx}s | rc=$wrk_rc] -----"
      echo "$wrk_out"
    } >> "$log_raw"

    local rps lat_raw lat_ms transfer_raw transfer_mibs total_req total_read_raw total_read_b bytes_per_req
    rps="$(echo "$wrk_out" | awk '/Requests\/sec:/{print $2; exit}')"
    lat_raw="$(echo "$wrk_out" | awk '/^[[:space:]]*Latency[[:space:]]+/{print $2; exit}')"
    lat_ms="$(convert_to_ms "${lat_raw:-ERR}")"
    transfer_raw="$(echo "$wrk_out" | awk '/Transfer\/sec:/{print $2; exit}')"
    transfer_mibs="$(convert_rate_to_mibs "${transfer_raw:-ERR}")"
    total_req="$(echo "$wrk_out" | awk '/requests in/{print $1; exit}')"
    total_read_raw="$(echo "$wrk_out" | awk '/requests in/{for(i=1;i<=NF;i++) if($i=="read") print $(i-1); exit}')"
    total_read_b="$(convert_bytes_raw "${total_read_raw:-0}")"
    bytes_per_req="$(awk -v b="$total_read_b" -v r="${total_req:-0}" 'BEGIN{if(r>0) printf "%.2f", b/r; else print "N/A"}')"

    if echo "$wrk_out" | grep -qiE "Socket errors:|Non-2xx or 3xx"; then
      echo "  [PERINGATAN] Ditemukan socket error / non-2xx pada $label Nginx Rep $rep!" | tee -a "$log_raw"
    fi

    read -r cpu_n read_n writ_n ram_used_n ram_buf_n ram_cach_n ram_tot_n dstat_rows_n <<< "$(parse_dstat_csv "$dstat_nginx")"

    if [ "$wrk_rc" -eq 0 ] && [ -n "$rps" ] && [ "$lat_ms" != "ERR" ] && [ "$dstat_rows_n" -gt 0 ]; then
      echo "${label},Stateless,${rep},${nginx_url},${rps},${lat_ms},N/A,N/A,${dur_nginx},${read_n},${writ_n},${cpu_n},${ram_used_n},${ram_buf_n},${ram_cach_n},${ram_tot_n},${dstat_rows_n},${bytes_per_req},${transfer_mibs}" >> "$csv_out"
      echo "  -> RPS=${rps} | Lat=${lat_ms}ms | CPU=${cpu_n}% | RAM=${ram_used_n}GiB (rows=${dstat_rows_n})"
    else
      echo "  [ERROR] Data Nginx $label Rep $rep tidak valid (rc=$wrk_rc, rps='$rps', lat='$lat_raw', dstat_rows=$dstat_rows_n). Tidak ditulis ke CSV." | tee -a "$log_raw"
      rep_failed=1
    fi
  else
    rep_failed=1
  fi

  sleep "$BETWEEN_WORKLOAD_SEC"

  # --- 2. POSTGRESQL (STATEFUL) ---
  echo "[$label - Rep $rep] Testing PostgreSQL (Stateful) -> $pg_endpoint" | tee -a "$log_raw"
  local dstat_pg="$out_dir/dstat_${key}_pg_rep${rep}.csv"
  if start_dstat "$dstat_pg"; then
    local t0 t1 dur_pg pgb_out pgb_rc
    t0="$(date +%s.%N)"
    pgb_out="$(PGPASSWORD="$DB_PASS" pgbench -h "$ACTIVE_PG_IP" -p "$PG_PORT" -U "$DB_USER" \
      -c "$PGBENCH_CLIENTS" -j "$PGBENCH_THREADS" -t "$PGBENCH_TRANS" "$DB_NAME" 2>&1)"
    pgb_rc=$?
    t1="$(date +%s.%N)"
    stop_dstat_clean
    dur_pg="$(awk -v a="$t0" -v b="$t1" 'BEGIN{printf "%.2f", b - a}')"

    {
      echo "----- [$label | PostgreSQL | Rep $rep | $pg_endpoint | dur=${dur_pg}s | rc=$pgb_rc] -----"
      echo "$pgb_out"
    } >> "$log_raw"

    local tps pglat pg_failed
    tps="$(echo "$pgb_out" | awk '/^tps = /{print $3; exit}')"
    pglat="$(echo "$pgb_out" | awk '/^latency average = /{print $4; exit}')"
    pg_failed="$(echo "$pgb_out" | awk '/^number of failed transactions:/{print $5; exit}')"
    pg_failed="${pg_failed:-0}"

    read -r cpu_p read_p writ_p ram_used_p ram_buf_p ram_cach_p ram_tot_p dstat_rows_p <<< "$(parse_dstat_csv "$dstat_pg")"

    if [ "$pgb_rc" -eq 0 ] && [ -n "$tps" ] && [ -n "$pglat" ] && [ "$dstat_rows_p" -gt 0 ]; then
      echo "${label},Stateful,${rep},${pg_endpoint},N/A,${pglat},${tps},${pg_failed},${dur_pg},${read_p},${writ_p},${cpu_p},${ram_used_p},${ram_buf_p},${ram_cach_p},${ram_tot_p},${dstat_rows_p},N/A,N/A" >> "$csv_out"
      echo "  -> TPS=${tps} | Lat=${pglat}ms | Rd=${read_p}MiB/s | Wr=${writ_p}MiB/s | CPU=${cpu_p}% | RAM=${ram_used_p}GiB (rows=${dstat_rows_p})"
      if [ "$pg_failed" != "0" ]; then
        echo "  [PERINGATAN] Terdapat $pg_failed transaksi gagal pada $label PG Rep $rep!" | tee -a "$log_raw"
      fi
    else
      echo "  [ERROR] Data PostgreSQL $label Rep $rep tidak valid (rc=$pgb_rc, tps='$tps', lat='$pglat', dstat_rows=$dstat_rows_p). Tidak ditulis ke CSV." | tee -a "$log_raw"
      rep_failed=1
    fi
  else
    rep_failed=1
  fi

  stop_platform_single "$key"
  return "$rep_failed"
}

run_single_platform_suite() {
  local key="$1"
  local label="$2"

  echo -e "\n=== MODE: PENGUJIAN $label SAJA (RUN_ID: $RUN_ID) ==="
  ensure_safe_run_dirs "$key" || { read -r -p "Tekan [Enter] untuk kembali..."; return; }

  run_warmup "$key" "$label" || { read -r -p "Tekan [Enter] untuk kembali..."; return; }

  local fail_count=0 i
  for i in $(seq 1 "$REPS"); do
    echo -e "\n--- Repetisi Ke-$i dari $REPS ($label) ---"
    if ! execute_platform_rep "$label" "$key" "$i"; then
      fail_count=$((fail_count + 1))
    fi
    if [ "$i" -lt "$REPS" ]; then
      sleep "$COOLDOWN_SEC"
    fi
  done

  echo -e "\n[SELESAI] Data $label tersimpan di: $(get_platform_dir "$key")"
  echo "          Repetisi gagal: $fail_count dari $REPS"
  read -r -p "Tekan [Enter] untuk kembali ke menu..."
}

run_all_platforms_suite() {
  echo -e "\n=== MODE: PENGUJIAN SEMUA PLATFORM (RUN_ID: $RUN_ID) ==="
  ensure_safe_run_dirs docker lxc kvm || { read -r -p "Tekan [Enter] untuk kembali..."; return; }

  local k lbl
  for k in docker lxc kvm; do
    case "$k" in
      docker) lbl="Docker" ;;
      lxc)    lbl="LXC" ;;
      kvm)    lbl="KVM" ;;
    esac
    if ! run_warmup "$k" "$lbl"; then
      echo "[ERROR] Warm-up $lbl gagal. Menghentikan sesi Uji SEMUA."
      read -r -p "Tekan [Enter] untuk kembali..."
      return
    fi
  done

  local fail_count=0 i
  for i in $(seq 1 "$REPS"); do
    echo -e "\n================================================================"
    echo "              REPETISI KE-$i DARI $REPS (SEMUA)                 "
    echo "================================================================"
    execute_platform_rep "Docker" "docker" "$i" || fail_count=$((fail_count + 1))
    sleep "$COOLDOWN_SEC"
    execute_platform_rep "LXC" "lxc" "$i" || fail_count=$((fail_count + 1))
    sleep "$COOLDOWN_SEC"
    execute_platform_rep "KVM" "kvm" "$i" || fail_count=$((fail_count + 1))
    if [ "$i" -lt "$REPS" ]; then
      sleep "$COOLDOWN_SEC"
    fi
  done

  echo -e "\n[SELESAI] Seluruh data baru tersimpan di:"
  echo "  - $DOCKER_DIR"
  echo "  - $LXC_DIR"
  echo "  - $KVM_DIR"
  echo "  Total kejadian repetisi-platform gagal: $fail_count"
  read -r -p "Tekan [Enter] untuk kembali ke menu..."
}

change_run_id_menu() {
  echo -e "\nRUN_ID saat ini : $RUN_ID"
  echo "Contoh hasil path:"
  echo "  $DOCKER_BASE_DIR/$RUN_ID"
  echo "  $LXC_BASE_DIR/$RUN_ID"
  echo "  $KVM_BASE_DIR/$RUN_ID"
  echo ""
  echo "Masukkan RUN_ID baru (huruf/angka/./_/-). Kosongkan untuk timestamp baru."
  read -r -p "RUN_ID: " new_id
  if [ -z "$new_id" ]; then
    local base_new="opsi_b_$(date +%Y%m%d_%H%M%S)"
    local candidate="$base_new"
    local seq=2
    while [ -e "$DOCKER_BASE_DIR/$candidate" ] || [ -e "$LXC_BASE_DIR/$candidate" ] || [ -e "$KVM_BASE_DIR/$candidate" ]; do
      candidate="${base_new}_${seq}"
      seq=$((seq + 1))
    done
    RUN_ID="$candidate"
  else
    local clean_id
    clean_id="$(sanitize_run_id "$new_id")"
    if [ -z "$clean_id" ]; then
      echo "[ERROR] RUN_ID tidak valid."
      sleep 2
      return
    fi
    RUN_ID="$clean_id"
  fi
  update_run_dirs
  echo "[OK] RUN_ID diperbarui ke: $RUN_ID"
  sleep 1.5
}

# ------------------------------------------------------------------------------
# MAIN LOOP
# ------------------------------------------------------------------------------
update_run_dirs
check_dependencies || exit 1

while true; do
  clear
  echo "================================================================"
  echo "     BENCHMARK SKRIPSI (REVISI BRIDGE) - $REPS REPETISI         "
  echo "================================================================"
  echo "RUN_ID aktif : $RUN_ID"
  echo "Target port  : HTTP :${NGINX_PORT} | PostgreSQL :${PG_PORT} (bridge IP langsung)"
  echo "----------------------------------------------------------------"
  echo "1. DRY RUN / SANITY CHECK & AUDIT KESETARAAN"
  echo "2. Uji DOCKER Saja -> ~/dockertestskripsi/$RUN_ID/"
  echo "3. Uji LXC Saja    -> ~/lxctestskripsi/$RUN_ID/"
  echo "4. Uji KVM Saja    -> ~/kvmtestskripsi/$RUN_ID/"
  echo "5. Uji SEMUA (Docker -> LXC -> KVM bergantian + warm-up)"
  echo "6. Ganti / Tetapkan RUN_ID folder output"
  echo "7. Keluar"
  echo "================================================================"
  read -r -p "Masukkan pilihan Anda [1-7]: " PILIHAN

  case "$PILIHAN" in
    1) run_sanity_check ;;
    2) run_single_platform_suite "docker" "Docker" ;;
    3) run_single_platform_suite "lxc" "LXC" ;;
    4) run_single_platform_suite "kvm" "KVM" ;;
    5) run_all_platforms_suite ;;
    6) change_run_id_menu ;;
    7) echo "Keluar."; exit 0 ;;
    *) echo "Pilihan tidak valid!"; sleep 1.5 ;;
  esac
done

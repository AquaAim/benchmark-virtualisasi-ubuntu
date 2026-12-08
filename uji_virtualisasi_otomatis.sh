#!/bin/bash

# ==============================================================================
# SKRIP EKSPERIMEN SKRIPSI: INTERAKTIF DOCKER / LXC / KVM
# Judul: Analisis Komparasi Performa Virtualisasi Docker, LXC, dan KVM
#        Menggunakan Beban Kerja Nginx dan PostgreSQL pada Lingkungan Ubuntu
# Peneliti: Muhammad Daffa' Zuhdi (2311102441034)
# ==============================================================================

# --- PATH FOLDER PENYIMPANAN DATA SKRIPSI ---
DOCKER_DIR="$HOME/dockertestskripsi"
LXC_DIR="$HOME/lxctestskripsi"
KVM_DIR="$HOME/kvmtestskripsi"

mkdir -p "$DOCKER_DIR" "$LXC_DIR" "$KVM_DIR"

LXC_IP="10.152.207.9"
KVM_IP="192.168.122.179"

DB_USER="postgres"
DB_PASS="password"
DB_NAME="benchdb"

WRK_THREADS=4
WRK_CONNS=100
WRK_DURATION="30s"

PGBENCH_CLIENTS=10
PGBENCH_THREADS=4
PGBENCH_TRANS=10000

init_csv() {
  local csv_path="$1"
  if [ ! -f "$csv_path" ]; then
    echo "Platform,Tipe_Workload,Repetisi,Throughput_ReqSec,Latensi_ms,TPS,Disk_Read_MBs,Disk_Write_MBs,Avg_CPU_Pct,Avg_RAM_MB" > "$csv_path"
  fi
}

init_csv "$DOCKER_DIR/ringkasan_hasil_docker.csv"
init_csv "$LXC_DIR/ringkasan_hasil_lxc.csv"
init_csv "$KVM_DIR/ringkasan_hasil_kvm.csv"

clean_host_cache() {
  sudo sync
  echo 3 | sudo tee /proc/sys/vm/drop_caches > /dev/null
  sleep 3
}

stop_all_platforms() {
  docker stop nginx-test postgres-test > /dev/null 2>&1
  lxc stop lxc-node > /dev/null 2>&1
  sudo virsh shutdown kvm-node > /dev/null 2>&1
  sleep 3
}

# ------------------------------------------------------------------------------
# FUNGSI DRY RUN / UJI COBA KELANCARAN (SANITY CHECK)
# ------------------------------------------------------------------------------
run_sanity_check() {
  echo -e "\n========================================================"
  echo "      MENJALANKAN DRY RUN / SANITY CHECK (UJI CEPAT)    "
  echo "========================================================"

  # 1. CHECK DOCKER
  echo -e "\n[1/3] Memeriksa Lingkungan DOCKER..."
  stop_all_platforms
  docker start nginx-test postgres-test > /dev/null 2>&1
  sleep 3

  echo -n "  -> Tes Nginx Docker (Port 8081): "
  HTTP_DOCKER=$(curl -s -o /dev/null -w "%{http_code}" http://localhost:8081/)
  if [ "$HTTP_DOCKER" == "200" ]; then
    echo "[OK] Nginx Berjalan (HTTP 200)"
  else
    echo "[ERROR] Nginx Gagal Merespons (HTTP $HTTP_DOCKER)"
  fi

  echo -n "  -> Tes PostgreSQL Docker (Port 5431): "
  PGB_CHECK_DOCKER=$(PGPASSWORD=$DB_PASS pgbench -h localhost -p 5431 -U $DB_USER -c 2 -j 2 -t 100 $DB_NAME 2>&1)
  if echo "$PGB_CHECK_DOCKER" | grep -q "tps ="; then
    echo "[OK] pgbench Siap & Terinisialisasi"
  else
    echo "[ERROR] pgbench Gagal! Jalankan inisialisasi 'pgbench -i -s 50 benchdb' terlebih dahulu."
    echo "        Detail Error: $(echo "$PGB_CHECK_DOCKER" | grep -i "error")"
  fi
  docker stop nginx-test postgres-test > /dev/null 2>&1

  # 2. CHECK LXC
  echo -e "\n[2/3] Memeriksa Lingkungan LXC..."
  lxc start lxc-node > /dev/null 2>&1
  sleep 5

  echo -n "  -> Tes Nginx LXC ($LXC_IP:80): "
  HTTP_LXC=$(curl -s -o /dev/null -w "%{http_code}" http://$LXC_IP/)
  if [ "$HTTP_LXC" == "200" ]; then
    echo "[OK] Nginx Berjalan (HTTP 200)"
  else
    echo "[ERROR] Nginx Gagal Merespons (HTTP $HTTP_LXC)"
  fi

  echo -n "  -> Tes PostgreSQL LXC ($LXC_IP:5432): "
  PGB_CHECK_LXC=$(PGPASSWORD=$DB_PASS pgbench -h $LXC_IP -p 5432 -U $DB_USER -c 2 -j 2 -t 100 $DB_NAME 2>&1)
  if echo "$PGB_CHECK_LXC" | grep -q "tps ="; then
    echo "[OK] pgbench Siap & Terinisialisasi"
  else
    echo "[ERROR] pgbench Gagal! Jalankan inisialisasi 'pgbench -i -s 50 benchdb' terlebih dahulu."
    echo "        Detail Error: $(echo "$PGB_CHECK_LXC" | grep -i "error")"
  fi
  lxc stop lxc-node > /dev/null 2>&1

  # 3. CHECK KVM
  echo -e "\n[3/3] Memeriksa Lingkungan KVM..."
  sudo virsh start kvm-node > /dev/null 2>&1
  sleep 12

  echo -n "  -> Tes Nginx KVM ($KVM_IP:80): "
  HTTP_KVM=$(curl -s -o /dev/null -w "%{http_code}" http://$KVM_IP/)
  if [ "$HTTP_KVM" == "200" ]; then
    echo "[OK] Nginx Berjalan (HTTP 200)"
  else
    echo "[ERROR] Nginx Gagal Merespons (HTTP $HTTP_KVM)"
  fi

  echo -n "  -> Tes PostgreSQL KVM ($KVM_IP:5432): "
  PGB_CHECK_KVM=$(PGPASSWORD=$DB_PASS pgbench -h $KVM_IP -p 5432 -U $DB_USER -c 2 -j 2 -t 100 $DB_NAME 2>&1)
  if echo "$PGB_CHECK_KVM" | grep -q "tps ="; then
    echo "[OK] pgbench Siap & Terinisialisasi"
  else
    echo "[ERROR] pgbench Gagal! Jalankan inisialisasi 'pgbench -i -s 50 benchdb' terlebih dahulu."
    echo "        Detail Error: $(echo "$PGB_CHECK_KVM" | grep -i "error")"
  fi
  sudo virsh shutdown kvm-node > /dev/null 2>&1

  echo -e "\n========================================================"
  echo "              SANITY CHECK SELESAI                     "
  echo "========================================================"
  read -p "Tekan [Enter] untuk kembali ke menu utama..."
}

# ------------------------------------------------------------------------------
# FUNGSI EKSEKUSI PENGUJIAN (10X REPETISI) - PURE DSTAT LOGGING
# ------------------------------------------------------------------------------
run_docker_test() {
  local rep=$1
  local csv_out="$DOCKER_DIR/ringkasan_hasil_docker.csv"
  local log_raw="$DOCKER_DIR/detail_raw_docker.txt"

  echo -e "\n[DOCKER - Repetisi $rep] Mematikan LXC & KVM..." | tee -a "$log_raw"
  lxc stop lxc-node > /dev/null 2>&1
  sudo virsh shutdown kvm-node > /dev/null 2>&1
  clean_host_cache

  docker start nginx-test postgres-test > /dev/null 2>&1
  sleep 4

  # 1. Nginx Stateless
  echo "[DOCKER] Testing Nginx (Stateless)..." | tee -a "$log_raw"
  dstat -cdm --output "$DOCKER_DIR/dstat_docker_nginx_rep${rep}.csv" 1 32 > /dev/null 2>&1 &
  DSTAT_PID=$!
  WRK_OUT=$(wrk -t$WRK_THREADS -c$WRK_CONNS -d$WRK_DURATION http://localhost:8081/)
  kill $DSTAT_PID > /dev/null 2>&1
  echo "$WRK_OUT" >> "$log_raw"

  RPS=$(echo "$WRK_OUT" | awk '/Requests\/sec:/ {print $2}')
  LAT=$(echo "$WRK_OUT" | awk '/Latency/ {print $2}' | head -n 1 | sed 's/ms//g' | sed 's/us//g')
  CPU_DOCKER_NGINX=$(awk -F',' 'NR>=8 && NF>=8 {cpu+=$1+$2; count++} END {if (count>0) print cpu/count; else print 0}' "$DOCKER_DIR/dstat_docker_nginx_rep${rep}.csv")
  RAM_DOCKER_NGINX=$(awk -F',' 'NR>=8 && NF>=8 {ram+=$8/1024; count++} END {if (count>0) print ram/count; else print 0}' "$DOCKER_DIR/dstat_docker_nginx_rep${rep}.csv")
  echo "Docker,Stateless,$rep,$RPS,$LAT,N/A,N/A,N/A,$CPU_DOCKER_NGINX,$RAM_DOCKER_NGINX" >> "$csv_out"

  sleep 5

  # 2. PostgreSQL Stateful
  echo "[DOCKER] Testing PostgreSQL (Stateful)..." | tee -a "$log_raw"
  dstat -cdm --output "$DOCKER_DIR/dstat_docker_pg_rep${rep}.csv" 1 45 > /dev/null 2>&1 &
  DSTAT_PID=$!

  PGB_OUT=$(PGPASSWORD=$DB_PASS pgbench -h localhost -p 5431 -U $DB_USER -c $PGBENCH_CLIENTS -j $PGBENCH_THREADS -t $PGBENCH_TRANS $DB_NAME 2>&1)
  kill $DSTAT_PID > /dev/null 2>&1
  echo "$PGB_OUT" >> "$log_raw"

  TPS=$(echo "$PGB_OUT" | awk '/tps =/ {print $3}' | head -n 1)
  PGLAT=$(echo "$PGB_OUT" | awk '/latency average =/ {print $4}')
  CPU_DOCKER_PG=$(awk -F',' 'NR>=8 && NF>=8 {cpu+=$1+$2; count++} END {if (count>0) print cpu/count; else print 0}' "$DOCKER_DIR/dstat_docker_pg_rep${rep}.csv")
  RAM_DOCKER_PG=$(awk -F',' 'NR>=8 && NF>=8 {ram+=$8/1024; count++} END {if (count>0) print ram/count; else print 0}' "$DOCKER_DIR/dstat_docker_pg_rep${rep}.csv")
  DISK_READ=$(awk -F',' 'NR>=8 && NF>=8 {read+=$6/1024/1024; count++} END {if (count>0) print read/count; else print 0}' "$DOCKER_DIR/dstat_docker_pg_rep${rep}.csv")
  DISK_WRITE=$(awk -F',' 'NR>=8 && NF>=8 {write+=$7/1024/1024; count++} END {if (count>0) print write/count; else print 0}' "$DOCKER_DIR/dstat_docker_pg_rep${rep}.csv")
  echo "Docker,Stateful,$rep,N/A,$PGLAT,$TPS,$DISK_READ,$DISK_WRITE,$CPU_DOCKER_PG,$RAM_DOCKER_PG" >> "$csv_out"

  docker stop nginx-test postgres-test > /dev/null 2>&1
}

run_lxc_test() {
  local rep=$1
  local csv_out="$LXC_DIR/ringkasan_hasil_lxc.csv"
  local log_raw="$LXC_DIR/detail_raw_lxc.txt"

  echo -e "\n[LXC - Repetisi $rep] Mematikan Docker & KVM..." | tee -a "$log_raw"
  docker stop nginx-test postgres-test > /dev/null 2>&1
  sudo virsh shutdown kvm-node > /dev/null 2>&1
  clean_host_cache

  lxc start lxc-node > /dev/null 2>&1
  sleep 6

  # 1. Nginx Stateless
  echo "[LXC] Testing Nginx (Stateless)..." | tee -a "$log_raw"
  dstat -cdm --output "$LXC_DIR/dstat_lxc_nginx_rep${rep}.csv" 1 32 > /dev/null 2>&1 &
  DSTAT_PID=$!
  WRK_OUT=$(wrk -t$WRK_THREADS -c$WRK_CONNS -d$WRK_DURATION http://$LXC_IP/)
  kill $DSTAT_PID > /dev/null 2>&1
  echo "$WRK_OUT" >> "$log_raw"

  RPS=$(echo "$WRK_OUT" | awk '/Requests\/sec:/ {print $2}')
  LAT=$(echo "$WRK_OUT" | awk '/Latency/ {print $2}' | head -n 1 | sed 's/ms//g' | sed 's/us//g')
  CPU_LXC_NGINX=$(awk -F',' 'NR>=8 && NF>=8 {cpu+=$1+$2; count++} END {if (count>0) print cpu/count; else print 0}' "$LXC_DIR/dstat_lxc_nginx_rep${rep}.csv")
  RAM_LXC_NGINX=$(awk -F',' 'NR>=8 && NF>=8 {ram+=$8/1024; count++} END {if (count>0) print ram/count; else print 0}' "$LXC_DIR/dstat_lxc_nginx_rep${rep}.csv")
  echo "LXC,Stateless,$rep,$RPS,$LAT,N/A,N/A,N/A,$CPU_LXC_NGINX,$RAM_LXC_NGINX" >> "$csv_out"

  sleep 5

  # 2. PostgreSQL Stateful
  echo "[LXC] Testing PostgreSQL (Stateful)..." | tee -a "$log_raw"
  dstat -cdm --output "$LXC_DIR/dstat_lxc_pg_rep${rep}.csv" 1 45 > /dev/null 2>&1 &
  DSTAT_PID=$!

  PGB_OUT=$(PGPASSWORD=$DB_PASS pgbench -h $LXC_IP -p 5432 -U $DB_USER -c $PGBENCH_CLIENTS -j $PGBENCH_THREADS -t $PGBENCH_TRANS $DB_NAME 2>&1)
  kill $DSTAT_PID > /dev/null 2>&1
  echo "$PGB_OUT" >> "$log_raw"

  TPS=$(echo "$PGB_OUT" | awk '/tps =/ {print $3}' | head -n 1)
  PGLAT=$(echo "$PGB_OUT" | awk '/latency average =/ {print $4}')
  CPU_LXC_PG=$(awk -F',' 'NR>=8 && NF>=8 {cpu+=$1+$2; count++} END {if (count>0) print cpu/count; else print 0}' "$LXC_DIR/dstat_lxc_pg_rep${rep}.csv")
  RAM_LXC_PG=$(awk -F',' 'NR>=8 && NF>=8 {ram+=$8/1024; count++} END {if (count>0) print ram/count; else print 0}' "$LXC_DIR/dstat_lxc_pg_rep${rep}.csv")
  DISK_READ=$(awk -F',' 'NR>=8 && NF>=8 {read+=$6/1024/1024; count++} END {if (count>0) print read/count; else print 0}' "$LXC_DIR/dstat_lxc_pg_rep${rep}.csv")
  DISK_WRITE=$(awk -F',' 'NR>=8 && NF>=8 {write+=$7/1024/1024; count++} END {if (count>0) print write/count; else print 0}' "$LXC_DIR/dstat_lxc_pg_rep${rep}.csv")
  echo "LXC,Stateful,$rep,N/A,$PGLAT,$TPS,$DISK_READ,$DISK_WRITE,$CPU_LXC_PG,$RAM_LXC_PG" >> "$csv_out"

  lxc stop lxc-node > /dev/null 2>&1
}

run_kvm_test() {
  local rep=$1
  local csv_out="$KVM_DIR/ringkasan_hasil_kvm.csv"
  local log_raw="$KVM_DIR/detail_raw_kvm.txt"

  echo -e "\n[KVM - Repetisi $rep] Mematikan Docker & LXC..." | tee -a "$log_raw"
  docker stop nginx-test postgres-test > /dev/null 2>&1
  lxc stop lxc-node > /dev/null 2>&1
  clean_host_cache

  sudo virsh start kvm-node > /dev/null 2>&1
  sleep 12

  # 1. Nginx Stateless
  echo "[KVM] Testing Nginx (Stateless)..." | tee -a "$log_raw"
  dstat -cdm --output "$KVM_DIR/dstat_kvm_nginx_rep${rep}.csv" 1 32 > /dev/null 2>&1 &
  DSTAT_PID=$!
  WRK_OUT=$(wrk -t$WRK_THREADS -c$WRK_CONNS -d$WRK_DURATION http://$KVM_IP/)
  kill $DSTAT_PID > /dev/null 2>&1
  echo "$WRK_OUT" >> "$log_raw"

  RPS=$(echo "$WRK_OUT" | awk '/Requests\/sec:/ {print $2}')
  LAT=$(echo "$WRK_OUT" | awk '/Latency/ {print $2}' | head -n 1 | sed 's/ms//g' | sed 's/us//g')
  CPU_KVM_NGINX=$(awk -F',' 'NR>=8 && NF>=8 {cpu+=$1+$2; count++} END {if (count>0) print cpu/count; else print 0}' "$KVM_DIR/dstat_kvm_nginx_rep${rep}.csv")
  RAM_KVM_NGINX=$(awk -F',' 'NR>=8 && NF>=8 {ram+=$8/1024; count++} END {if (count>0) print ram/count; else print 0}' "$KVM_DIR/dstat_kvm_nginx_rep${rep}.csv")
  echo "KVM,Stateless,$rep,$RPS,$LAT,N/A,N/A,N/A,$CPU_KVM_NGINX,$RAM_KVM_NGINX" >> "$csv_out"

  sleep 5

  # 2. PostgreSQL Stateful
  echo "[KVM] Testing PostgreSQL (Stateful)..." | tee -a "$log_raw"
  dstat -cdm --output "$KVM_DIR/dstat_kvm_pg_rep${rep}.csv" 1 45 > /dev/null 2>&1 &
  DSTAT_PID=$!

  PGB_OUT=$(PGPASSWORD=$DB_PASS pgbench -h $KVM_IP -p 5432 -U $DB_USER -c $PGBENCH_CLIENTS -j $PGBENCH_THREADS -t $PGBENCH_TRANS $DB_NAME 2>&1)
  kill $DSTAT_PID > /dev/null 2>&1
  echo "$PGB_OUT" >> "$log_raw"

  TPS=$(echo "$PGB_OUT" | awk '/tps =/ {print $3}' | head -n 1)
  PGLAT=$(echo "$PGB_OUT" | awk '/latency average =/ {print $4}')
  CPU_KVM_PG=$(awk -F',' 'NR>=8 && NF>=8 {cpu+=$1+$2; count++} END {if (count>0) print cpu/count; else print 0}' "$KVM_DIR/dstat_kvm_pg_rep${rep}.csv")
  RAM_KVM_PG=$(awk -F',' 'NR>=8 && NF>=8 {ram+=$8/1024; count++} END {if (count>0) print ram/count; else print 0}' "$KVM_DIR/dstat_kvm_pg_rep${rep}.csv")
  DISK_READ=$(awk -F',' 'NR>=8 && NF>=8 {read+=$6/1024/1024; count++} END {if (count>0) print read/count; else print 0}' "$KVM_DIR/dstat_kvm_pg_rep${rep}.csv")
  DISK_WRITE=$(awk -F',' 'NR>=8 && NF>=8 {write+=$7/1024/1024; count++} END {if (count>0) print write/count; else print 0}' "$KVM_DIR/dstat_kvm_pg_rep${rep}.csv")
  echo "KVM,Stateful,$rep,N/A,$PGLAT,$TPS,$DISK_READ,$DISK_WRITE,$CPU_KVM_PG,$RAM_KVM_PG" >> "$csv_out"

  sudo virsh shutdown kvm-node > /dev/null 2>&1
}

# --- TAMPILAN MENU INTERAKTIF ---
while true; do
  clear
  echo "========================================================"
  echo "    PILIH PLATFORM UNTUK BENCHMARK SKRIPSI (10X)        "
  echo "========================================================"
  echo "1. DRY RUN / TES KELANCARAN (Cek koneksi & pgbench)"
  echo "2. Uji DOCKER Saja -> Simpan ke ~/dockertestskripsi/"
  echo "3. Uji LXC Saja    -> Simpan ke ~/lxctestskripsi/"
  echo "4. Uji KVM Saja    -> Simpan ke ~/kvmtestskripsi/"
  echo "5. Uji SEMUA (Docker -> LXC -> KVM bergantian)"
  echo "6. Keluar"
  echo "========================================================"
  read -p "Masukkan pilihan Anda [1-6]: " PILIHAN

  case $PILIHAN in
    1)
      run_sanity_check
      ;;
    2)
      echo -e "\n=== MODE: PENGUJIAN DOCKER SAJA ==="
      stop_all_platforms
      clean_host_cache
      
      echo "[WARM-UP] Pemanasan Docker..."
      docker start nginx-test postgres-test > /dev/null 2>&1
      sleep 4
      wrk -t2 -c20 -d10s http://localhost:8081/ > /dev/null 2>&1
      PGPASSWORD=$DB_PASS pgbench -h localhost -p 5431 -U $DB_USER -c 4 -j 2 -t 1000 $DB_NAME > /dev/null 2>&1
      docker stop nginx-test postgres-test > /dev/null 2>&1
      sleep 5

      for i in {1..10}; do
        echo -e "\n--- Repetisi Ke-$i (Docker) ---"
        run_docker_test $i
        sleep 10
      done
      echo -e "\n[SELESAI] Data Docker tersimpan di: $DOCKER_DIR"
      read -p "Tekan [Enter] untuk kembali ke menu..."
      ;;
    3)
      echo -e "\n=== MODE: PENGUJIAN LXC SAJA ==="
      stop_all_platforms
      clean_host_cache

      echo "[WARM-UP] Pemanasan LXC..."
      lxc start lxc-node > /dev/null 2>&1
      sleep 6
      wrk -t2 -c20 -d10s http://$LXC_IP/ > /dev/null 2>&1
      PGPASSWORD=$DB_PASS pgbench -h $LXC_IP -p 5432 -U $DB_USER -c 4 -j 2 -t 1000 $DB_NAME > /dev/null 2>&1
      lxc stop lxc-node > /dev/null 2>&1
      sleep 5

      for i in {1..10}; do
        echo -e "\n--- Repetisi Ke-$i (LXC) ---"
        run_lxc_test $i
        sleep 10
      done
      echo -e "\n[SELESAI] Data LXC tersimpan di: $LXC_DIR"
      read -p "Tekan [Enter] untuk kembali ke menu..."
      ;;
    4)
      echo -e "\n=== MODE: PENGUJIAN KVM SAJA ==="
      stop_all_platforms
      clean_host_cache

      echo "[WARM-UP] Pemanasan KVM..."
      sudo virsh start kvm-node > /dev/null 2>&1
      sleep 12
      wrk -t2 -c20 -d10s http://$KVM_IP/ > /dev/null 2>&1
      PGPASSWORD=$DB_PASS pgbench -h $KVM_IP -p 5432 -U $DB_USER -c 4 -j 2 -t 1000 $DB_NAME > /dev/null 2>&1
      sudo virsh shutdown kvm-node > /dev/null 2>&1
      sleep 5

      for i in {1..10}; do
        echo -e "\n--- Repetisi Ke-$i (KVM) ---"
        run_kvm_test $i
        sleep 10
      done
      echo -e "\n[SELESAI] Data KVM tersimpan di: $KVM_DIR"
      read -p "Tekan [Enter] untuk kembali ke menu..."
      ;;
    5)
      echo -e "\n=== MODE: PENGUJIAN SEMUA PLATFORM ==="
      stop_all_platforms
      clean_host_cache

      for i in {1..10}; do
        echo -e "\n========================================================"
        echo "               REPETISI KE-$i DARI 10                   "
        echo "========================================================"
        run_docker_test $i
        sleep 10
        run_lxc_test $i
        sleep 10
        run_kvm_test $i
        sleep 10
      done
      echo -e "\n[SELESAI] Seluruh data tersimpan di folder masing-masing!"
      read -p "Tekan [Enter] untuk kembali ke menu..."
      ;;
    6)
      echo "Keluar."
      exit 0
      ;;
    *)
      echo "Pilihan tidak valid!"
      sleep 2
      ;;
  esac
done

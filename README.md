# Benchmark Performa Virtualisasi: Docker, LXC, dan KVM

Repositori ini berisi skrip otomatisasi pengujian eksperimental untuk penelitian skripsi:
**Analisis Komparasi Performa Virtualisasi Docker, LXC, dan KVM Menggunakan Beban Kerja Nginx dan PostgreSQL pada Lingkungan Ubuntu**

- **Peneliti:** Muhammad Daffa' Zuhdi (2311102441034)
- **Program Studi:** Teknik Informatika – Universitas Muhammadiyah Kalimantan Timur (UMKT)

## Struktur Berkas
- `uji_virtualisasi_otomatis.sh` : Skrip Bash interaktif (`v2.0`) untuk menjalankan pemeriksaan kesiapan lingkungan (*sanity check*), pemanasan (*warm-up*), dan pengujian terisolasi 10x repetisi secara bergantian (*interleaved*: Docker → LXC → KVM) menggunakan jaringan *Linux virtual bridge* langsung beserta perekaman utilisasi CPU, RAM, dan Disk I/O.
- `README.md` : Dokumentasi singkat, konfigurasi lingkungan, dan panduan eksekusi.

> **Catatan Data Penelitian:** Sesuai pedoman penulisan skripsi UMKT, berkas data mentah hasil pengukuran (`.csv` dan log mentah `.txt`) tidak diunggah ke repositori ini. Seluruh data lengkap 10 repetisi dilampirkan pada naskah skripsi dan dapat direproduksi dengan menjalankan skrip ini pada lingkungan yang setara.

## Lingkungan Pengujian
- **Host:** Dell OptiPlex 5060 Micro (Intel Core i5-8500T, 16 GB RAM DDR4, SSD NVMe 1 TB), Ubuntu Desktop 26.04.1 LTS
- **Platform & Node:**
  - Docker (`nginx-test`, `postgres-test`) via *bridge* `docker0` (port asli `:80` dan `:5432`)
  - LXC (`lxc-node`) via *bridge* `lxdbr0`
  - KVM (`kvm-node`) via *bridge* `virbr0`
- **Beban Kerja:**
  - *Stateless* (Nginx): `wrk -t4 -c100 -d30s`
  - *Stateful* (PostgreSQL 16.15): `pgbench -c 10 -j 4 -t 10000` (`scaling factor: 50`, 100.000 transaksi/repetisi)
- **Utilitas Prasyarat:** `wrk`, `postgresql-client` (`pgbench`), `pcp-dstat` (perintah `dstat`), dan `curl` (dengan akses `sudo` untuk `virsh` dan `drop_caches`).

## Cara Menjalankan
Jalankan sebagai *user* biasa (bukan `sudo ./uji_virtualisasi_otomatis.sh`) agar kepemilikan berkas tetap di direktori *home* pengguna:

```bash
chmod +x uji_virtualisasi_otomatis.sh
sudo -v
./uji_virtualisasi_otomatis.sh
```

1. Pilih menu **`[1]`** terlebih dahulu untuk *Dry Run / Sanity Check & Audit Kesetaraan* (verifikasi koneksi *bridge*, versi layanan, dan verifikasi SHA256).
2. Pilih menu **`[5]`** untuk mengeksekusi pengujian penuh 10x repetisi bergantian (`Docker -> LXC -> KVM` + *warm-up*). Setiap eksekusi otomatis disimpan ke subfolder `RUN_ID` terpisah di `~/dockertestskripsi/`, `~/lxctestskripsi/`, dan `~/kvmtestskripsi/`.

## Riwayat Versi
- **`v2.0`:** Penyetaraan akses jaringan *bridge* langsung tanpa `docker-proxy`/DNAT *port-forwarding*, deteksi IP otomatis, tahap pemanasan (*warm-up*), eksekusi *interleaved* 10x repetisi, sinkronisasi `virsh shutdown`, konversi satuan `pcp-dstat` ke `GiB` dan `MiB/s`, pencatatan metadata otomatis, isolasi subfolder `RUN_ID`, dan pengecekan SHA256.
- **`v1.0`:** Arsip skrip pengujian versi awal.

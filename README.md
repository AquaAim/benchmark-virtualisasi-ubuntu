# Benchmark Performa Virtualisasi: Docker, LXC, dan KVM

Repositori ini berisi skrip otomatisasi pengujian eksperimental untuk penelitian skripsi:
**Analisis Komparasi Performa Virtualisasi Docker, LXC, dan KVM Menggunakan Beban Kerja Nginx dan PostgreSQL pada Lingkungan Ubuntu**

- **Peneliti:** Muhammad Daffa' Zuhdi (2311102441034)
- **Program Studi:** Teknik Informatika – Universitas Muhammadiyah Kalimantan Timur (UMKT)

## Struktur Berkas
- `uji_virtualisasi_otomatis.sh` : Skrip Bash interaktif untuk menjalankan pengujian terisolasi (10x repetisi) pada beban kerja *stateless* (Nginx) dan *stateful* (PostgreSQL) beserta perekaman utilisasi CPU, RAM, dan Disk I/O.
- `README.md` : Dokumentasi singkat dan panduan eksekusi skrip.

## Prasyarat Sistem
- OS Host: Ubuntu dengan layanan **Docker**, **LXC**, dan **KVM/libvirt** terkonfigurasi.
- Utilitas pengujian: `wrk`, `postgresql-client` (`pgbench`), `dstat`, dan `curl`.

## Cara Menjalankan
```bash
chmod +x uji_virtualisasi_otomatis.sh
./uji_virtualisasi_otomatis.sh

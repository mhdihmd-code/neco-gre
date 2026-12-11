<div align="center">

# 🚀 NECO Multi-GRE Tunnel Manager (Pro)

**High-Performance, Kernel-Space Multi-GRE Tunneling & Port Forwarding Suite for Linux**  
**اسکریپت حرفه‌ای مدیریت، بهینه‌سازی و ساخت چندین تانل هم‌زمان GRE بین سرورهای ایران و خارج**

[![Platform](https://img.shields.io/badge/Platform-Ubuntu%20%7C%20Debian-blue.svg)](#)
[![Kernel](https://img.shields.io/badge/Mode-Kernel%20Space%20GRE-green.svg)](#)
[![Persistence](https://img.shields.io/badge/Persistence-Systemd%20%2B%20Watchdog-orange.svg)](#)

[English Documentation](#-english-documentation) • [راهنمای کامل فارسی](#-راهنمای-کامل-فارسی)

</div>

---

## 🌐 English Documentation

### Overview
**NECO Multi-GRE Manager** is a lightweight, zero-bloat Bash utility engineered to establish and manage multiple isolated **GRE (Generic Routing Encapsulation)** tunnels simultaneously between IRAN (relay/entry) and FOREIGN (exit/endpoint) Linux servers.

Unlike user-space tunneling tools that introduce context-switching overhead, NECO operates directly inside the **Linux Kernel Space**, delivering near-line-rate throughput, low latency, and stable UDP/TCP forwarding for gaming, VoIP, and high-traffic proxy workloads.

---

### ✨ Key Features

* **Unlimited Simultaneous GRE Tunnels (`NECO-1` to `NECO-250`):** Uses unique GRE `key` identifiers and isolated `/30` internal subnets (`10.10.ID.1` ↔ `10.10.ID.2`) so dozens of tunnels run concurrently without interface or routing collisions.
* **Multi-Core Packet Distribution (RPS / RFS):** Automatically calculates the server's CPU core bitmask and configures Receive Packet Steering (`rps_cpus`) and Receive Flow Steering (`rps_sock_flow_entries`), preventing single-core CPU bottlenecks under heavy traffic.
* **Raw `NOTRACK` Firewall Bypass:** Exempts outer GRE packets (IP Protocol 47) from `conntrack` state tracking in the `raw` iptables table, reducing per-packet processing latency and memory overhead.
* **Gaming & Small-Packet QoS (`Minimize-Delay`):** Automatically prioritizes small packets (`0–256` bytes, including gaming UDP ticks and TCP `SYN`/`ACK` packets) with `TOS Minimize-Delay` so heavy downloads do not cause ping spikes.
* **Clean OS Default Buffers + Switchable Congestion Control:** Preserves native OS socket buffers to avoid mobile/ISP policer throttling. Defaults to **`CUBIC + fq_codel`** for consistent real-world throughput and allows one-click persistent switching to **`BBR + fq`**.
* **Flexible Port Forwarding & Port Mapping:** Forwards both **TCP** and **UDP** traffic using static `SNAT` and `ESTABLISHED,RELATED` fast-path rules. Supports single ports (`443`), lists (`443,8443`), ranges (`2000:3000`), and destination port mapping (`9091>443`).
* **Dynamic MTU & Auto-MSS Clamping:** Supports custom MTU (`1280`–`1472`, default `1440`) with live editing that automatically recalculates TCP `MSS` (`MTU - 80`) to prevent packet fragmentation on 4G/5G and PPPoE connections.
* **Auto-Heal Watchdog (`neco-watchdog.service`):** Optional background systemd daemon that checks internal tunnel reachability every 60 seconds and automatically rebuilds frozen or unresponsive tunnels.
* **Bulk IP Update & Live Traffic Stats:** Update IRAN or FOREIGN public IPs across all saved tunnels in seconds and monitor live `RX/TX` bandwidth usage per interface.
* **Reboot Persistence & Hardening:** Automatically restores all tunnels, routes, and firewall rules on boot (`neco-gre.service`), while dropping external public ICMP scans on FOREIGN servers.

---

### ⚙️ Architecture & How It Works

1. **Isolated Addressing & Tunnel Encapsulation:**
   Each Tunnel ID (`X`) creates a dedicated virtual interface named `NECO-X` with `key X` and `ttl 255`:
   * **FOREIGN Server (`Location 2`):** Assigned `10.10.X.1/30` (acts as the tunnel endpoint).
   * **IRAN Server (`Location 1`):** Assigned `10.10.X.2/30` (acts as the NAT/forwarding gateway).
2. **Traffic Flow:**
   ```text
   [Client] ──(TCP/UDP)──▶ [IRAN Public IP : Port]
                               │  (PREROUTING DNAT + MSS Clamp + QoS)
                               ▼
                         [NECO-X: 10.10.X.2] ══(GRE Key X / Raw NOTRACK)══▶ [NECO-X: 10.10.X.1]
                                                                                   │
                                                                                   ▼
                                                                          [FOREIGN Service]
   ```
3. **Kernel & Firewall Pipeline:**
   * **Outer GRE Packets:** Bypass `conntrack` via `iptables -t raw -j NOTRACK` and are distributed across all CPU cores via `RPS`.
   * **Inner User Packets:** Routed through `FORWARD` with `ESTABLISHED,RELATED` at rule #1, clamped to `MTU - 80` to avoid fragmentation, and translated via static `SNAT` (faster than dynamic `MASQUERADE`).

---

### 📦 Installation & Update

Run the following command as `root` on **both** IRAN and FOREIGN servers:

```bash
bash <(curl -Ls [https://raw.githubusercontent.com/mhdihmd-code/neco-gre/main/install.sh](https://raw.githubusercontent.com/mhdihmd-code/neco-gre/main/install.sh))
```

**Force Instant Update (Bypassing GitHub CDN Cache):**
```bash
curl -fsSL "[https://raw.githubusercontent.com/mhdihmd-code/neco-gre/main/neco-gre.sh?t=$(date](https://raw.githubusercontent.com/mhdihmd-code/neco-gre/main/neco-gre.sh?t=$(date) +%s)" -o /usr/local/bin/neco-gre && chmod +x /usr/local/bin/neco-gre && sudo neco-gre
```

Once installed, open the management panel anytime by typing:
```bash
sudo neco-gre
```

---

### 🛠️ Step-by-Step Setup Guide

1. **Configure the FOREIGN Server First:**
   * Run `sudo neco-gre` and select **`1`** (*Add New Tunnel*).
   * Choose **`2`** (*FOREIGN*).
   * Enter a **Tunnel ID** (e.g., `1`). *Must match on both servers.*
   * Enter the **IRAN Server IP** and **FOREIGN Server IP**.
   * Enter **MTU** (press `Enter` for default `1440`, or use `1380`–`1400` for mobile/gaming optimization).
2. **Configure the IRAN Server Second:**
   * Run `sudo neco-gre` and select **`1`** (*Add New Tunnel*).
   * Choose **`1`** (*IRAN*).
   * Enter the **same Tunnel ID** (`1`), **IRAN IP**, **FOREIGN IP**, and **MTU**.
   * Enter the ports to forward (e.g., `443,8443`, `2000:3000`, or mapped `9091>443`).
3. **Verify Connectivity:**
   * Select **`6`** (*Test Tunnel Connection*) to ping the peer internal IP (`10.10.1.1` ↔ `10.10.1.2`).
   * Select **`9`** to enable the **Auto-Heal Watchdog** for automatic recovery during network disruptions.

---

### 📋 Interactive Menu Reference

| Option | Action | Description |
| :---: | :--- | :--- |
| **`1`** | **Add New Tunnel** | Creates a persistent GRE tunnel (`NECO-X`) with optional port mapping (`9091>443`). |
| **`2`** | **List Tunnels & Traffic** | Displays tunnel IDs, roles, peer IPs, internal IPs, MTU, ports, `RX/TX` traffic, and `UP/DOWN` status. |
| **`3`** | **Edit Tunnel Ports** | Updates forwarded ports or port mappings on IRAN tunnels without downtime. |
| **`4`** | **Edit Tunnel MTU** | Changes tunnel MTU live and automatically recalculates matching TCP `MSS` rules. |
| **`5`** | **Bulk Update Server IP** | Replaces old IRAN or FOREIGN public IPs across all saved tunnels at once. |
| **`6`** | **Test Tunnel Connection** | Sends ICMP probes directly through the `NECO-X` interface to verify peer reachability. |
| **`7`** | **Restart / Reapply All** | Rebuilds all tunnels, RPS core masks, and firewall rules from `/etc/neco-gre/`. |
| **`8`** | **Switch CUBIC / BBR** | Toggles persistently between `CUBIC + fq_codel` (default) and `BBR + fq`. |
| **`9`** | **Auto-Heal Watchdog** | Enables/disables the 60-second background health monitor or views recovery logs. |
| **`10`** | **Performance & Status** | Shows active congestion control, CPU RPS bitmask, `NOTRACK` status, QoS, and interface MTUs. |
| **`11`** | **Delete a Tunnel** | Cleanly removes the virtual interface, config file, and all associated `iptables` rules. |

---

### 📂 System Files & Services

* **Executable Binary:** `/usr/local/bin/neco-gre`
* **Tunnel Configurations:** `/etc/neco-gre/tun_<ID>.conf`
* **Congestion Control Config:** `/etc/neco-gre/cc.conf`
* **Kernel Parameters:** `/etc/sysctl.d/99-neco-gre.conf`
* **Boot Persistence Service:** `neco-gre.service`
* **Watchdog Service & Log:** `neco-watchdog.service` (`/var/log/neco-watchdog.log`)

---
---

## 🇮🇷 راهنمای کامل فارسی

### معرفی پروژه
**NECO Multi-GRE Manager** یک ابزار سبک، سریع و حرفه‌ای برای ساخت و مدیریت هم‌زمان چندین تانل **GRE** بین سرورهای **ایران** و **خارج** است.

برخلاف تانل‌های فضای کاربری (User-Space) که مصرف پردازنده بالا و تأخیر اضافه دارند، این اسکریپت مستقیماً در **هسته لینوکس (Kernel Space)** اجرا می‌شود و بدون ایجاد سربار اضافی، بالاترین پایداری و کمترین تأخیر را برای ترافیک **TCP** و **UDP** (گیم آنلاین، تماس صوتی و سرویس‌های پرمصرف) فراهم می‌کند.

---

### ✨ قابلیت‌های کلیدی

* **ساخت بی‌نهایت تانل هم‌زمان (`NECO-1` تا `NECO-250`):** استفاده از کلید (`key`) اختصاصی و ساب‌نت مجزا (`10.10.ID.1` و `10.10.ID.2`) برای هر تانل تا چندین سرور خارج بدون هیچ‌گونه تداخل به یک سرور ایران متصل شوند.
* **توزیع پردازش روی تمام هسته‌های پردازنده (RPS / RFS):** محاسبه خودکار ماسک هسته‌های CPU و اعمال آن روی اینترفیس‌های `NECO` تا در ترافیک سنگین، بار پردازش بین تمام هسته‌ها تقسیم شود و روی یک هسته قفل نکند.
* **معافیت `NOTRACK` برای بسته‌های GRE:** حذف رهگیری وضعیت (`conntrack`) از بسته‌های بیرونی پروتکل ۴۷ در جدول `raw` فایروال که باعث کاهش تأخیر پردازش هر بسته و سبک ماندن منابع سرور می‌شود.
* **اولویت‌بندی هوشمند بسته‌های گیم و سبک (QoS):** علامت‌گذاری خودکار بسته‌های کوچک (زیر ۲۵۶ بایت شامل بسته‌های UDP بازی و TCP ACK/SYN) با اولویت `Minimize-Delay` تا دانلود سنگین کاربران باعث پرش پینگ بازی نشود.
* **حفظ بافرهای استاندارد کرنل + انتخاب دستی `CUBIC` و `BBR`:** دست‌نخورده ماندن بافرهای پیش‌فرض سیستم‌عامل برای جلوگیری از محدودیت سرعت اپراتورها (به‌خصوص اینترنت موبایل)، با پیش‌فرض **`CUBIC + fq_codel`** و امکان تغییر دائمی به **`BBR + fq`** از داخل منو.
* **فوروارد پورت منعطف و تبدیل پورت (Port Mapping):** پشتیبانی از پورت تکی (`443`)، چندتایی (`443,8443`)، بازه پورت (`2000:3000`) و تبدیل پورت مقصد (`9091>443`) به‌صورت هم‌زمان برای **TCP** و **UDP** با استفاده از `SNAT` ثابت.
* **ویرایش زنده MTU و تنظیم خودکار MSS:** امکان تغییر MTU بین `1280` تا `1472` (پیش‌فرض `1440`) از داخل منو که به‌صورت خودکار مقدار `TCPMSS` را روی `MTU - 80` تنظیم می‌کند تا بسته‌ها در اینترنت 4G/5G تکه‌تکه نشوند.
* **نگهبان خودکار اتصال (Auto-Heal Watchdog):** سرویس پس‌زمینه که هر ۶۰ ثانیه ارتباط داخلی تانل‌ها را بررسی می‌کند و در صورت فریز شدن یا اختلال شبکه، همان تانل را بدون دخالت دستی بازسازی می‌نماید.
* **تغییر دسته‌جمعی آی‌پی و آمار ترافیک زنده:** امکان جایگزینی یک‌جای آی‌پی ایران یا خارج در تمام تانل‌ها هنگام تغییر IP سرور، همراه با نمایش مصرف لحظه‌ای دانلود و آپلود (`RX/TX`) هر تانل.
* **پایداری کامل پس از ریبوت و امنیت پایه:** بازگردانی خودکار تمام تانل‌ها و قوانین فایروال هنگام بوت سرور (`neco-gre.service`) و مسدودسازی پینگ عمومی روی سرور خارج برای جلوگیری از اسکن.

---

### ⚙️ معماری و نحوه عملکرد فنی

1. **آی‌پی‌دهی داخلی ایزوله:**
   به ازای هر شماره تانل (`ID`)، یک اینترفیس مجازی با نام `NECO-ID` ساخته می‌شود:
   * **سرور خارج (`Location 2`):** آی‌پی داخلی `10.10.ID.1/30` را می‌گیرد.
   * **سرور ایران (`Location 1`):** آی‌پی داخلی `10.10.ID.2/30` را می‌گیرد و وظیفه هدایت پورت‌ها را بر عهده دارد.
2. **مسیر حرکت بسته‌ها:**
   ```text
   [کاربر] ──(TCP/UDP)──▶ [آی‌پی عمومی ایران : پورت]
                             │  (تغییر مقصد DNAT + تنظیم MSS + اولویت‌بندی QoS)
                             ▼
                       [NECO-X: 10.10.X.2] ══(تونل GRE با کلید X / بدون رهگیری NOTRACK)══▶ [NECO-X: 10.10.X.1]
                                                                                                 │
                                                                                                 ▼
                                                                                        [سرویس سرور خارج]
   ```

---

### 📦 نصب و به‌روزرسانی

دستور زیر را با دسترسی **`root`** روی **هر دو سرور ایران و خارج** اجرا کنید:

```bash
bash <(curl -Ls [https://raw.githubusercontent.com/mhdihmd-code/neco-gre/main/install.sh](https://raw.githubusercontent.com/mhdihmd-code/neco-gre/main/install.sh))
```

**دستور آپدیت فوری (بدون معطلی برای کش گیتهاب):**
```bash
curl -fsSL "[https://raw.githubusercontent.com/mhdihmd-code/neco-gre/main/neco-gre.sh?t=$(date](https://raw.githubusercontent.com/mhdihmd-code/neco-gre/main/neco-gre.sh?t=$(date) +%s)" -o /usr/local/bin/neco-gre && chmod +x /usr/local/bin/neco-gre && sudo neco-gre
```

پس از نصب، هر زمان که بخواهید وارد منوی مدیریت شوید، کافی است دستور زیر را بزنید:
```bash
sudo neco-gre
```

---

### 🛠️ راهنمای گام‌به‌گام راه‌اندازی

1. **تنظیم روی سرور خارج (مرحله اول):**
   * دستور `sudo neco-gre` را اجرا کرده و گزینه **`1`** (*Add New Tunnel*) را بزنید.
   * عدد **`2`** (*FOREIGN*) را انتخاب کنید.
   * یک شماره **Tunnel ID** بین `1` تا `250` وارد کنید (این عدد باید در هر دو سرور یکسان باشد).
   * **آی‌پی سرور ایران** و **آی‌پی سرور خارج** را وارد کنید.
   * مقدار **MTU** را وارد کنید (برای مقدار پیش‌فرض `1440` کلید `Enter` را بزنید؛ برای گیم و اینترنت موبایل عدد `1380` یا `1400` پیشنهاد می‌شود).
2. **تنظیم روی سرور ایران (مرحله دوم):**
   * دستور `sudo neco-gre` را اجرا کرده و گزینه **`1`** را بزنید.
   * عدد **`1`** (*IRAN*) را انتخاب کنید.
   * همان **Tunnel ID** قبلی، **آی‌پی ایران**، **آی‌پی خارج** و **MTU** را وارد کنید.
   * پورت‌های مورد نظر برای انتقال را وارد کنید (مثال: `443,8443` یا بازه `2000:3000` یا تبدیل پورت `9091>443`).
3. **تست و فعال‌سازی نگهبان خودکار:**
   * با گزینه **`6`** (*Test Tunnel Connection*) پینگ داخلی دو سرور را تست کنید.
   * با گزینه **`9`** سرویس **Auto-Heal Watchdog** را فعال کنید تا در صورت اختلال موقت شبکه، تانل به‌صورت خودکار بازیابی شود.

---

### 📋 راهنمای گزینه‌های منوی مدیریت

| گزینه | عنوان | کاربرد |
| :---: | :--- | :--- |
| **`1`** | **Add New Tunnel** | ساخت تانل جدید به همراه ثبت خودکار در Systemd و پشتیبانی از تبدیل پورت (`9091>443`). |
| **`2`** | **List Tunnels & Traffic** | نمایش لیست تانل‌ها، آی‌پی‌ها، MTU، پورت‌ها، حجم ترافیک مصرفی (`RX/TX`) و وضعیت `UP/DOWN`. |
| **`3`** | **Edit Tunnel Ports** | ویرایش سریع پورت‌های فورواردشده روی سرور ایران بدون نیاز به حذف تانل. |
| **`4`** | **Edit Tunnel MTU** | تغییر زنده MTU تانل و تنظیم خودکار مقدار `MSS` متناسب با آن. |
| **`5`** | **Bulk Update Server IP** | تغییر دسته‌جمعی آی‌پی سرور ایران یا خارج در تمام تانل‌های ذخیره‌شده تنها با یک دستور. |
| **`6`** | **Test Tunnel Connection** | تست پینگ مستقیم از داخل اینترفیس `NECO-X` برای اطمینان از سلامت ارتباط دو سرور. |
| **`7`** | **Restart / Reapply All** | بازسازی مجدد تمام تانل‌ها، قوانین فایروال و توزیع چند‌هسته‌ای پردازنده. |
| **`8`** | **Switch CUBIC / BBR** | تغییر دائمی الگوریتم شبکه بین `CUBIC + fq_codel` (پیش‌فرض) و `BBR + fq` با راهنمای فارسی. |
| **`9`** | **Auto-Heal Watchdog** | فعال/غیرفعال‌سازی نگهبان خودکار اتصال (بررسی هر ۶۰ ثانیه) و مشاهده گزارش قطعی‌ها. |
| **`10`** | **Performance & Status** | نمایش وضعیت کامل بهینه‌سازی‌ها (الگوریتم فعال، ماسک هسته‌های CPU، `NOTRACK` و QoS). |
| **`11`** | **Delete a Tunnel** | حذف کامل تانل، فایل تنظیمات و تمام قوانین `iptables` مربوط به آن. |

---

### 📂 مسیر فایل‌ها و سرویس‌های سیستمی

* **فایل اجرایی اصلی:** `/usr/local/bin/neco-gre`
* **فایل‌های کانفیگ تانل‌ها:** `/etc/neco-gre/tun_<ID>.conf`
* **تنظیمات الگوریتم کنترل ازدحام:** `/etc/neco-gre/cc.conf`
* **پارامترهای کرنل:** `/etc/sysctl.d/99-neco-gre.conf`
* **سرویس پایداری هنگام بوت:** `neco-gre.service`
* **سرویس نگهبان خودکار و لاگ:** `neco-watchdog.service` (`/var/log/neco-watchdog.log`)

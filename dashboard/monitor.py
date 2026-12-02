
#!/usr/bin/env python3

import os
import time
import socket
import platform
import subprocess
from datetime import datetime

BASE_DIR = os.path.dirname(os.path.abspath(__file__))

_previous_cpu = None
_previous_net = None
_previous_time = None


# ==========================================
# 基础工具
# ==========================================

def read_file(path, default=""):
    try:
        with open(path, "r") as f:
            return f.read().strip()
    except Exception:
        return default


def command(cmd):
    try:
        return subprocess.check_output(
            cmd,
            stderr=subprocess.DEVNULL,
            text=True,
            timeout=3
        ).strip()
    except Exception:
        return ""


# ==========================================
# CPU 信息
# ==========================================

def get_cpu_usage():
    global _previous_cpu

    try:
        with open("/proc/stat", "r") as f:
            values = list(map(int, f.readline().split()[1:]))

        idle = values[3] + values[4]
        total = sum(values)

        if _previous_cpu is None:
            _previous_cpu = (idle, total)
            return 0

        old_idle, old_total = _previous_cpu
        _previous_cpu = (idle, total)

        total_delta = total - old_total
        idle_delta = idle - old_idle

        if total_delta <= 0:
            return 0

        return round(
            (1 - idle_delta / total_delta) * 100,
            1
        )

    except Exception:
        return 0


def get_cpu_frequency():
    frequencies = []

    try:
        cpus = os.listdir("/sys/devices/system/cpu")
    except Exception:
        cpus = []

    for cpu in sorted(cpus):
        if not cpu.startswith("cpu") or not cpu[3:].isdigit():
            continue

        path = (
            f"/sys/devices/system/cpu/"
            f"{cpu}/cpufreq/scaling_cur_freq"
        )

        value = read_file(path)

        if value.isdigit():
            frequencies.append(int(value) / 1000)

    if frequencies:
        return round(sum(frequencies) / len(frequencies))

    return 0


def get_cpu_info():
    info = {}

    try:
        with open("/proc/cpuinfo", "r") as f:
            for line in f:
                if ":" not in line:
                    continue

                key, value = line.split(":", 1)

                if key.strip() in (
                    "model name",
                    "Hardware",
                    "Processor"
                ):
                    info["model"] = value.strip()
                    break

    except Exception:
        pass

    return info.get(
        "model",
        platform.processor() or "ARM Processor"
    )


# ==========================================
# 内存信息
# ==========================================

def get_memory():
    data = {}

    try:
        with open("/proc/meminfo", "r") as f:
            for line in f:
                parts = line.split()

                if len(parts) >= 2:
                    data[parts[0].rstrip(":")] = int(parts[1])

    except Exception:
        pass

    total = data.get("MemTotal", 0)
    available = data.get(
        "MemAvailable",
        data.get("MemFree", 0)
    )

    used = total - available

    swap_total = data.get("SwapTotal", 0)
    swap_free = data.get("SwapFree", 0)

    swap_used = swap_total - swap_free

    return {
        "total": round(total / 1024, 1),
        "used": round(used / 1024, 1),
        "available": round(available / 1024, 1),

        "percent": round(
            used / total * 100,
            1
        ) if total else 0,

        "swap_total": round(swap_total / 1024, 1),
        "swap_used": round(swap_used / 1024, 1),

        "swap_percent": round(
            swap_used / swap_total * 100,
            1
        ) if swap_total else 0
    }


# ==========================================
# CPU 温度
# ==========================================

def get_temperature():
    try:
        zones = sorted(os.listdir("/sys/class/thermal"))
    except Exception:
        zones = []

    for zone in zones:
        if not zone.startswith("thermal_zone"):
            continue

        base = f"/sys/class/thermal/{zone}"

        temp = read_file(base + "/temp")
        sensor_type = read_file(base + "/type")

        if temp.isdigit():
            return {
                "value": round(int(temp) / 1000, 1),
                "type": sensor_type
            }

    return {
        "value": 0,
        "type": "unknown"
    }


# ==========================================
# 系统负载
# ==========================================

def get_load():
    try:
        values = read_file("/proc/loadavg").split()

        return {
            "1": values[0],
            "5": values[1],
            "15": values[2]
        }

    except Exception:
        return {
            "1": "0",
            "5": "0",
            "15": "0"
        }


# ==========================================
# 系统运行时间
# ==========================================

def get_uptime():
    try:
        seconds = float(
            read_file("/proc/uptime").split()[0]
        )

        days = int(seconds // 86400)
        hours = int(seconds % 86400 // 3600)
        minutes = int(seconds % 3600 // 60)

        if days:
            return f"{days}天 {hours}小时"

        if hours:
            return f"{hours}小时 {minutes}分钟"

        return f"{minutes}分钟"

    except Exception:
        return "未知"


# ==========================================
# 网络信息
# ==========================================

def get_network():
    global _previous_net, _previous_time

    rx = 0
    tx = 0

    try:
        with open("/proc/net/dev", "r") as f:
            for line in f.readlines()[2:]:
                name, data = line.split(":", 1)

                if name.strip() != "eth0":
                    continue

                values = list(map(int, data.split()))

                rx = values[0]
                tx = values[8]

    except Exception:
        pass

    now = time.time()

    rx_speed = 0
    tx_speed = 0

    if _previous_net is not None:
        old_rx, old_tx = _previous_net

        delta_time = now - _previous_time

        if (
            delta_time > 0
            and rx >= old_rx
            and tx >= old_tx
        ):
            rx_speed = (rx - old_rx) / delta_time
            tx_speed = (tx - old_tx) / delta_time

    _previous_net = (rx, tx)
    _previous_time = now

    ip = command([
        "bash",
        "-c",
        "ip -4 -o addr show eth0 | "
        "awk '{print $4}' | cut -d/ -f1"
    ])

    return {
        "interface": "eth0",
        "ip": ip,
        "rx_bytes": rx,
        "tx_bytes": tx,
        "rx_speed": round(rx_speed, 1),
        "tx_speed": round(tx_speed, 1),
        "connected": bool(ip)
    }


# ==========================================
# 磁盘信息
# ==========================================

def get_disks():
    disks = []

    try:
        output = command(["df", "-PT"])

        for line in output.splitlines()[1:]:
            parts = line.split()

            if len(parts) < 7:
                continue

            filesystem = parts[0]
            fs_type = parts[1]

            try:
                total = int(parts[2])
                used = int(parts[3])
                available = int(parts[4])
                percent = int(parts[5].rstrip("%"))
            except (ValueError, IndexError):
                continue

            mount = parts[6]

            if filesystem.startswith("tmpfs"):
                continue

            disks.append({
                "filesystem": filesystem,
                "type": fs_type,
                "mount": mount,
                "total": round(total / 1024 / 1024, 2),
                "used": round(used / 1024 / 1024, 2),
                "available": round(
                    available / 1024 / 1024,
                    2
                ),
                "percent": percent
            })

    except Exception:
        pass

    return disks


# ==========================================
# systemd 服务状态
# ==========================================

def service_status(name):
    result = command([
        "systemctl",
        "is-active",
        name
    ])

    return {
        "name": name,
        "status": result if result else "unknown",
        "running": result == "active"
    }


def get_services():
    """
    统一获取服务状态。

    每个服务只查询一次 systemd，
    同时提供给顶部状态栏和下方服务列表。
    """

    service_names = [
        "alist",
        "onecloud-dashboard",
        "ssh",
        "filebrowser"
    ]

    services = {
        name: service_status(name)
        for name in service_names
    }

    # 下方服务列表
    services_list = list(services.values())

    # 顶部状态栏
    header_status = {
        "ssh": services["ssh"]["running"],
        "alist": services["alist"]["running"],
        "filebrowser": services["filebrowser"]["running"]
    }

    return services_list, header_status


# ==========================================
# 系统信息
# ==========================================

def get_system():
    return {
        "hostname": socket.gethostname(),

        "os": "Ubuntu",

        "distribution": command([
            "lsb_release",
            "-ds"
        ]),

        "kernel": platform.release(),

        "architecture": platform.machine(),

        "time": datetime.now().astimezone().strftime(
            "%Y-%m-%d %H:%M:%S"
        ),

        "uptime": get_uptime()
    }


# ==========================================
# 汇总监控数据
# ==========================================

def collect():

    # 统一获取服务状态
    services, header_status = get_services()

    return {
        "timestamp": time.time(),

        "cpu": {
            "usage": get_cpu_usage(),
            "frequency": get_cpu_frequency(),
            "cores": os.cpu_count() or 1,
            "model": get_cpu_info()
        },

        "memory": get_memory(),

        "temperature": get_temperature(),

        "load": get_load(),

        "network": get_network(),

        "disks": get_disks(),

        "system": get_system(),

        # 下方服务状态列表
        "services": services,

        # 顶部 SSH、AList、File Browser 状态
        "service_status": header_status
    }


# ==========================================
# 独立运行测试
# ==========================================

if __name__ == "__main__":
    import json

    print(
        json.dumps(
            collect(),
            indent=2,
            ensure_ascii=False
        )
    )

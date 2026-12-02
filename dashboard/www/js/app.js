const $ = id => document.getElementById(id);

function formatBytes(bytes) {
    if (!bytes) return "0 B";

    const units = ["B", "KB", "MB", "GB", "TB"];
    let i = 0;

    while (bytes >= 1024 && i < units.length - 1) {
        bytes /= 1024;
        i++;
    }

    return `${bytes.toFixed(2)} ${units[i]}`;
}

function formatSpeed(bytes) {
    return formatBytes(bytes) + "/s";
}

function setText(id, value) {
    const element = $(id);

    if (element) {
        element.textContent = value ?? "--";
    }
}

function setProgress(id, value) {
    const element = $(id);

    if (element) {
        element.style.width = `${Math.max(0, Math.min(value, 100))}%`;
    }
}
// 更新顶部服务状态
function updateHeaderService(id, running, available = true) {
    const dot = $(id + "StatusDot");
    const text = $(id + "StatusText");

    if (!dot || !text) return;

    dot.classList.remove("online", "offline", "checking");

    if (!available) {
        dot.classList.add("checking");
        text.textContent = "检测失败";
    } else if (running) {
        dot.classList.add("online");
        text.textContent = "运行中";
    } else {
        dot.classList.add("offline");
        text.textContent = "已停止";
    }
}

// 更新 SSH、AList、File Browser 状态
function updateHeaderServices(services) {
    if (!services) {
        ["ssh", "alist", "filebrowser"].forEach(name => {
            updateHeaderService(name, false, false);
        });
        return;
    }

    updateHeaderService("ssh", services.ssh);
    updateHeaderService("alist", services.alist);
    updateHeaderService("filebrowser", services.filebrowser);
}
function renderDisks(disks) {
    const container = $("disks");

    container.innerHTML = "";

    disks.forEach(disk => {
        const item = document.createElement("div");
        item.className = "disk-item";

        item.innerHTML = `
            <div class="disk-header">
                <span>${disk.mount}</span>
                <span>${disk.percent}%</span>
            </div>

            <div class="disk-progress">
                <div style="width:${disk.percent}%"></div>
            </div>

            <div class="disk-detail">
                ${disk.used} GB / ${disk.total} GB
                · 可用 ${disk.available} GB
                · ${disk.type}
            </div>
        `;

        container.appendChild(item);
    });
}

function renderServices(services) {
    const container = $("services");

    container.innerHTML = "";

    services.forEach(service => {
        const running = service.running;

        const item = document.createElement("div");
        item.className = "service-item";

        item.innerHTML = `
            <span>${service.name}</span>

            <span class="service-status">
                <span class="service-dot ${
                    running ? "service-running" : "service-stopped"
                }"></span>

                ${running ? "运行中" : service.status}
            </span>
        `;

        container.appendChild(item);
    });
}

function renderApps(apps) {
    const container = $("apps");

    container.innerHTML = "";

    apps.filter(app => app.enabled).forEach(app => {
        const link = document.createElement("a");

        link.className = "app-item";

        link.href = `http://${location.hostname}:${app.port}`;
        link.target = "_blank";

        link.innerHTML = `
            <div class="app-icon">▣</div>

            <div>
                <div class="app-name">${app.name}</div>
                <div class="app-description">${app.description}</div>
            </div>
        `;

        container.appendChild(link);
    });
}

function update(data) {
    if (!data || !data.cpu) return;

    // CPU
    setText("cpuModel", data.cpu.model);
    setText("cpuCores", `${data.cpu.cores} 核`);
    setText("cpuFreq", `${data.cpu.frequency} MHz`);
    setText("cpuUsage", `${data.cpu.usage}%`);
    setText("frequency", `${data.cpu.frequency} MHz`);

    setProgress("cpuBar", data.cpu.usage);

    // Memory
    setText("memTotal", `${data.memory.total} MB`);
    setText("swapTotal", `${data.memory.swap_total} MB`);
    setText("memUsage", `${data.memory.percent}%`);

    setProgress("memBar", data.memory.percent);

    // Temperature
    setText("temperature", `${data.temperature.value} °C`);

    // Load
    setText(
        "load",
        `${data.load["1"]} / ${data.load["5"]} / ${data.load["15"]}`
    );

    // Uptime
    setText("uptime", data.system.uptime);

    // Network
    setText("networkInterface", data.network.interface);
    setText("ipAddress", data.network.ip || "未连接");

    setText("downloadSpeed", formatSpeed(data.network.rx_speed));
    setText("uploadSpeed", formatSpeed(data.network.tx_speed));

    setText("rxTotal", formatBytes(data.network.rx_bytes));
    setText("txTotal", formatBytes(data.network.tx_bytes));

    // System
    setText("hostname", data.system.hostname);
    setText("distribution", data.system.distribution);
    setText("systemOS", data.system.os);
    setText("kernel", data.system.kernel);
    setText("architecture", data.system.architecture);
    setText("systemArchitecture", data.system.architecture);
    setText("systemTime", data.system.time);
    setText("footerTime", data.system.time);

    // Disk
    renderDisks(data.disks);

    // Services
    renderServices(data.services);

    // Header service status
    updateHeaderServices(data.service_status);
}

async function refresh() {
    try {
        const response = await fetch("/api/status", {
            cache: "no-store"
        });

        if (!response.ok) {
            throw new Error("API unavailable");
        }

        update(await response.json());

    } catch (error) {
        console.error("Dashboard refresh error:", error);
    }
}

async function loadApps() {
    try {
        const response = await fetch("/api/apps");

        if (!response.ok) return;

        renderApps(await response.json());

    } catch (error) {
        console.error("Application load error:", error);
    }
}

$("themeBtn").addEventListener("click", () => {
    document.body.classList.toggle("dark");
});

loadApps();
refresh();

setInterval(refresh, 3000);

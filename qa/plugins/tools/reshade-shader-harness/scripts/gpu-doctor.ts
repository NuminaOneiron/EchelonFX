/**
 * Cross-platform GPU capability report. Vulkan enumeration through vkexec is
 * authoritative for execution; Windows CIM data is inventory-only.
 */
import * as fs from "node:fs";
import * as path from "node:path";
import { execFile } from "node:child_process";
import { loadConfigs } from "../tools/harness/src/config.ts";
import { resolveTool } from "../tools/harness/src/platform.ts";
import {
  classifyGpuVendor,
  parseVulkanDeviceReport,
  selectVulkanDevice,
  type GpuVendor,
  type VulkanDeviceInfo,
} from "./gpu-devices.ts";

interface Probe { code: number; stdout: string; stderr: string; error?: string }

function runFile(bin: string, args: string[], timeout = 20000): Promise<Probe> {
  return new Promise((resolve) => {
    execFile(bin, args, { timeout, encoding: "utf8", windowsHide: true, env: process.env },
      (error, stdout, stderr) => {
        const e = error as (Error & { code?: number }) | null;
        resolve({
          code: e ? (typeof e.code === "number" ? e.code : 1) : 0,
          stdout: stdout ?? "",
          stderr: stderr ?? "",
          error: e?.message.split("\n")[0],
        });
      });
  });
}

function pathExecutable(names: string[]): string | null {
  const suffixes = process.platform === "win32"
    ? (process.env.PATHEXT ?? ".EXE;.CMD;.BAT").split(";")
    : [""];
  for (const folder of (process.env.PATH ?? "").split(path.delimiter).filter(Boolean)) {
    for (const name of names) for (const suffix of suffixes) {
      const candidate = path.join(folder, name.toLowerCase().endsWith(suffix.toLowerCase()) ? name : name + suffix);
      if (fs.existsSync(candidate)) return candidate;
    }
  }
  return null;
}

function loaderPath(): string | null {
  if (process.platform === "win32") {
    const candidate = path.join(process.env.SystemRoot ?? "C:\\Windows", "System32", "vulkan-1.dll");
    return fs.existsSync(candidate) ? candidate : null;
  }
  return [
    "/lib/x86_64-linux-gnu/libvulkan.so.1",
    "/usr/lib/x86_64-linux-gnu/libvulkan.so.1",
    "/usr/lib/libvulkan.so.1",
  ].find((candidate) => fs.existsSync(candidate)) ?? null;
}

function pnpVendorId(value: unknown): number | undefined {
  if (typeof value !== "string") return undefined;
  const match = value.match(/VEN_([0-9A-F]{4})/i);
  return match ? Number.parseInt(match[1], 16) : undefined;
}

async function windowsDisplayAdapters(): Promise<{ adapters: unknown[]; error?: string }> {
  const powershell = pathExecutable(["powershell.exe", "pwsh.exe", "powershell", "pwsh"]);
  if (!powershell) return { adapters: [], error: "PowerShell not found" };
  const command = "Get-CimInstance Win32_VideoController | Select-Object Name,PNPDeviceID,DriverVersion,Status | ConvertTo-Json -Compress";
  const probe = await runFile(powershell, ["-NoProfile", "-NonInteractive", "-Command", command], 15000);
  if (probe.code !== 0) return { adapters: [], error: probe.error ?? probe.stderr.trim() };
  try {
    const parsed = JSON.parse(probe.stdout || "[]") as Record<string, unknown> | Record<string, unknown>[];
    const list = Array.isArray(parsed) ? parsed : [parsed];
    return {
      adapters: list.filter((item) => item && typeof item === "object").map((item) => {
        const name = typeof item.Name === "string" ? item.Name : "Unknown adapter";
        const vendorId = pnpVendorId(item.PNPDeviceID);
        return {
          name,
          pnpDeviceId: item.PNPDeviceID ?? null,
          driverVersion: item.DriverVersion ?? null,
          status: item.Status ?? null,
          vendorId: vendorId ?? null,
          vendor: classifyGpuVendor({ name, vendorId }),
        };
      }),
    };
  } catch (error) {
    return { adapters: [], error: "CIM JSON parse failed: " + (error as Error).message };
  }
}

function icdInventory(): { files: string[]; software: string[] } {
  if (process.platform !== "linux") return { files: [], software: [] };
  const files: string[] = [];
  for (const folder of ["/usr/share/vulkan/icd.d", "/etc/vulkan/icd.d", "/usr/local/share/vulkan/icd.d"]) {
    try {
      files.push(...fs.readdirSync(folder).filter((item) => item.endsWith(".json")).map((item) => path.join(folder, item)));
    } catch {
      // Optional ICD folder is absent.
    }
  }
  for (const value of [process.env.VK_DRIVER_FILES, process.env.VK_ICD_FILENAMES, process.env.HARNESS_VULKAN_ICD]) {
    if (value) files.push(...value.split(path.delimiter).filter((item) => item.endsWith(".json")));
  }
  const root = loadConfigs(undefined).root;
  const lvp = path.join(root, "tools", "bin", "lavapipe", "libvulkan_lvp.so");
  if (fs.existsSync(lvp)) files.push(lvp);
  const unique = [...new Set(files)];
  return { files: unique, software: unique.filter((item) => /lvp|lavapipe|swiftshader|swrast/i.test(item)) };
}

function selfTest(): number {
  const fixtures: VulkanDeviceInfo[] = [
    { name: "NVIDIA GeForce fixture", type: "discrete", vendorId: 0x10de },
    { name: "AMD Radeon fixture", type: "integrated", vendorId: 0x1002 },
    { name: "Intel fixture", type: "integrated", vendorId: 0x8086 },
    { name: "Microsoft basic render driver", type: "cpu", vendorId: 0x1414 },
    { name: "AMD Radeon legacy-name fixture", type: "integrated" },
  ];
  const report = parseVulkanDeviceReport(JSON.stringify({ available: true, devices: fixtures }));
  const amd = selectVulkanDevice(report.devices, { preferredVendors: ["amd"], excludeCpu: true });
  const nvidia = selectVulkanDevice(report.devices, { preferredVendors: ["nvidia"], excludeCpu: true });
  const cpu = selectVulkanDevice(report.devices, { explicitIndex: 3, preferredVendors: ["nvidia", "amd"], excludeCpu: true });
  const range = selectVulkanDevice(report.devices, { explicitIndex: 99 });
  const checks = [
    classifyGpuVendor({ vendorId: 0x10de }) === "nvidia",
    classifyGpuVendor({ vendorId: 0x1002 }) === "amd",
    classifyGpuVendor({ vendorId: 0x8086 }) === "intel",
    classifyGpuVendor({ name: "AMD Radeon legacy-name fixture" }) === "amd",
    report.available && report.devices.length === fixtures.length,
    amd.device?.vendorId === 0x1002,
    nvidia.device?.vendorId === 0x10de,
    cpu.device === null && cpu.reason?.includes("CPU device"),
    range.device === null && range.reason?.includes("out of range"),
    !parseVulkanDeviceReport("not json").available,
  ];
  const failures = checks.filter((passed) => !passed).length;
  console.log("GPU device detection self-test: " + (checks.length - failures) + "/" + checks.length + " passed");
  return failures === 0 ? 0 : 1;
}

async function main(): Promise<number> {
  const args = process.argv.slice(2);
  const json = args.includes("--json");
  const strict = args.includes("--strict");
  const requireVendor = args.includes("--require-nvidia-amd");
  const self = args.includes("--self-test");
  if (args.some((arg) => !["--json", "--strict", "--require-nvidia-amd", "--self-test"].includes(arg))) {
    console.error("usage: gpu-doctor.ts [--json] [--strict] [--require-nvidia-amd] [--self-test]");
    return 2;
  }
  if (self) return selfTest();

  const cfg = loadConfigs(undefined);
  const suffix = process.platform === "win32" ? ".exe" : "";
  const glslangBundled = path.join(cfg.root, "tools", "bin", "glslang", "bin", "glslangValidator" + suffix);
  const spirvBundled = path.join(cfg.root, "tools", "bin", "spirv-tools", "spirv-val" + suffix);
  const glslang = fs.existsSync(glslangBundled) ? glslangBundled : pathExecutable(["glslangValidator", "glslang"]);
  const spirvVal = fs.existsSync(spirvBundled) ? spirvBundled : pathExecutable(["spirv-val"]);
  const loader = loaderPath();
  const adapters = process.platform === "win32" ? await windowsDisplayAdapters() : { adapters: [] as unknown[] };
  const executor = resolveTool(cfg.root, "vkexec");
  let executorAvailable = false;
  let devices: VulkanDeviceInfo[] = [];
  let executorDetail = "vkexec executable not found";
  if (executor) {
    const probe = await runFile(executor, ["self-check"]);
    const report = parseVulkanDeviceReport(probe.stdout);
    devices = report.devices;
    executorAvailable = probe.code === 0 && report.available;
    executorDetail = executorAvailable
      ? devices.map((item) => item.name + " [" + classifyGpuVendor(item) + ", " + item.type + "]").join("; ")
      : report.error ?? probe.error ?? probe.stderr.trim() ?? ("vkexec exit " + probe.code);
  }

  const hardware = devices.filter((item) =>
    item.type !== "cpu" && ["nvidia", "amd"].includes(classifyGpuVendor(item)));
  const selected = selectVulkanDevice(devices, { preferredVendors: ["nvidia", "amd"], excludeCpu: true });
  const lvp = icdInventory();
  const capabilities = [
    { name: "Vulkan loader", present: loader !== null, detail: loader ?? "not found" },
    { name: "vkexec physical-device probe", present: executorAvailable, detail: executorDetail },
    { name: "NVIDIA/AMD Vulkan device", present: hardware.length > 0, detail: hardware.map((item) => classifyGpuVendor(item).toUpperCase() + " " + item.name).join("; ") || "none enumerated" },
    { name: "glslangValidator", present: glslang !== null, detail: glslang ?? "not installed" },
    { name: "spirv-val", present: spirvVal !== null, detail: spirvVal ?? "not installed" },
  ];
  if (process.platform === "linux") {
    capabilities.push(
      { name: "Vulkan ICD inventory", present: lvp.files.length > 0, detail: lvp.files.join(", ") || "none" },
      { name: "software Vulkan ICD", present: lvp.software.length > 0, detail: lvp.software.join(", ") || "none" },
    );
  }
  const result = {
    platform: process.platform,
    executable: executorAvailable,
    hardwareDetected: hardware.length > 0,
    selectedDevice: selected.device && selected.index !== null
      ? { index: selected.index, vendor: classifyGpuVendor(selected.device), ...selected.device }
      : null,
    devices,
    windowsDisplayAdapters: adapters.adapters,
    windowsInventoryError: adapters.error ?? null,
    capabilities,
  };
  if (json) console.log(JSON.stringify(result, null, 2));
  else {
    console.log("Vulkan execution host: " + (executorAvailable ? "available" : "unavailable"));
    console.log("NVIDIA/AMD physical GPU: " + (hardware.length > 0 ? hardware.map((item) => item.name).join(", ") : "not enumerated"));
    for (const item of capabilities) {
      console.log("  " + (item.present ? "[x] " : "[ ] ") + item.name + ": " + item.detail);
    }
  }
  if (requireVendor && (!executorAvailable || hardware.length === 0)) return 1;
  if (strict && !executorAvailable) return 1;
  return 0;
}

if (import.meta.main) {
  main().then((code) => process.exit(code));
}

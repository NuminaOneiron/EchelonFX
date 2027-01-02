/**
 * Shared Vulkan physical-device identification and selection rules.
 *
 * Vulkan vendorID is authoritative when it contains a PCI vendor ID.
 * Device-name matching is retained only for older executors that predate
 * vendorID reporting.
 */
export type GpuVendor = "nvidia" | "amd" | "intel" | "other" | "unknown";

export interface VulkanDeviceInfo {
  name: string;
  type: string;
  api?: string;
  vendorId?: number;
  deviceId?: number;
  driverVersion?: number;
  maxImageDimension2D?: number;
  timestampPeriodNs?: number;
}

export interface VulkanDeviceReport {
  available: boolean;
  devices: VulkanDeviceInfo[];
  error?: string;
}

export interface DeviceSelectionOptions {
  explicitIndex?: number | null;
  explicitName?: string | null;
  preferredVendors?: GpuVendor[] | null;
  excludeCpu?: boolean;
}

export interface DeviceSelection {
  index: number | null;
  device: VulkanDeviceInfo | null;
  reason: string | null;
}

const PCI_VENDOR_NVIDIA = 0x10de;
const PCI_VENDOR_AMD = 0x1002;
const PCI_VENDOR_INTEL = 0x8086;

function numericVendorId(value: unknown): number | undefined {
  if (typeof value === "number" && Number.isInteger(value) && value >= 0) return value & 0xffff;
  if (typeof value === "string" && /^(?:0x[0-9a-f]+|\d+)$/i.test(value)) {
    const parsed = Number(value);
    if (Number.isSafeInteger(parsed) && parsed >= 0) return parsed & 0xffff;
  }
  return undefined;
}

/** Classify NVIDIA/AMD/Intel using Vulkan PCI vendor IDs before name hints. */
export function classifyGpuVendor(device: { vendorId?: unknown; name?: unknown }): GpuVendor {
  const id = numericVendorId(device.vendorId);
  if (id === PCI_VENDOR_NVIDIA) return "nvidia";
  if (id === PCI_VENDOR_AMD) return "amd";
  if (id === PCI_VENDOR_INTEL) return "intel";

  const name = typeof device.name === "string" ? device.name : "";
  if (/\b(nvidia|geforce|quadro|tesla)\b/i.test(name)) return "nvidia";
  if (/\b(amd|radeon|ati|firepro|instinct)\b/i.test(name)) return "amd";
  if (/\bintel\b/i.test(name)) return "intel";
  return id === undefined ? "unknown" : "other";
}

/**
 * Parse vkexec's self-check JSON and reject incomplete device records. The
 * native executor includes vendorID/deviceID from VkPhysicalDeviceProperties.
 */
export function parseVulkanDeviceReport(output: string): VulkanDeviceReport {
  const start = output.indexOf("{");
  if (start < 0) return { available: false, devices: [], error: "vkexec self-check returned no JSON object" };

  let raw: unknown;
  try {
    raw = JSON.parse(output.slice(start));
  } catch (error) {
    return {
      available: false,
      devices: [],
      error: "vkexec self-check returned malformed JSON: " + (error as Error).message,
    };
  }

  if (!raw || typeof raw !== "object" || Array.isArray(raw)) {
    return { available: false, devices: [], error: "vkexec self-check JSON root is not an object" };
  }

  const report = raw as { available?: unknown; devices?: unknown; error?: unknown };
  if (!Array.isArray(report.devices)) {
    return {
      available: false,
      devices: [],
      error: typeof report.error === "string" ? report.error : "vkexec self-check JSON has no devices array",
    };
  }

  const devices: VulkanDeviceInfo[] = [];
  for (const item of report.devices) {
    if (!item || typeof item !== "object" || Array.isArray(item)) continue;
    const source = item as Record<string, unknown>;
    if (typeof source.name !== "string" || !source.name.trim()
        || typeof source.type !== "string" || !source.type.trim()) continue;

    const device: VulkanDeviceInfo = {
      name: source.name,
      type: source.type.toLowerCase(),
    };
    if (typeof source.api === "string") device.api = source.api;
    for (const key of ["vendorId", "deviceId", "driverVersion", "maxImageDimension2D", "timestampPeriodNs"] as const) {
      const value = source[key];
      if (typeof value === "number" && Number.isFinite(value)) device[key] = value;
    }
    devices.push(device);
  }

  return {
    available: report.available === true && devices.length > 0,
    devices,
    error: report.available === true && devices.length === 0
      ? "vkexec reported an available host but returned no valid physical-device records"
      : undefined,
  };
}

/** Prefer discrete hardware, then integrated hardware; never choose a CPU device for native mode. */
export function selectVulkanDevice(
  devices: VulkanDeviceInfo[],
  options: DeviceSelectionOptions = {},
): DeviceSelection {
  const allowedVendors = options.preferredVendors?.length
    ? new Set(options.preferredVendors)
    : null;
  const eligible = devices
    .map((device, index) => ({ device, index, vendor: classifyGpuVendor(device) }))
    .filter(({ device, vendor }) => !(options.excludeCpu && device.type === "cpu")
      && (!allowedVendors || allowedVendors.has(vendor)));

  if (options.explicitIndex !== undefined && options.explicitIndex !== null) {
    if (!Number.isInteger(options.explicitIndex) || options.explicitIndex < 0
        || options.explicitIndex >= devices.length) {
      return {
        index: null,
        device: null,
        reason: "requested Vulkan device index " + options.explicitIndex + " is out of range (" + devices.length + " device(s))",
      };
    }
    const candidate = eligible.find((item) => item.index === options.explicitIndex);
    if (!candidate) {
      const device = devices[options.explicitIndex];
      const vendor = classifyGpuVendor(device);
      return {
        index: null,
        device: null,
        reason: "requested Vulkan device '" + device.name + "' is not eligible"
          + (options.excludeCpu && device.type === "cpu" ? " (CPU device)" : " (vendor " + vendor + ")"),
      };
    }
    return { index: candidate.index, device: candidate.device, reason: null };
  }

  if (options.explicitName) {
    const wanted = options.explicitName.toLowerCase();
    const candidate = eligible.find((item) => item.device.name.toLowerCase().includes(wanted));
    if (!candidate) {
      return {
        index: null,
        device: null,
        reason: "no eligible Vulkan device name contains '" + options.explicitName + "'",
      };
    }
    return { index: candidate.index, device: candidate.device, reason: null };
  }

  const rank = (type: string): number => {
    if (type === "discrete") return 0;
    if (type === "integrated") return 1;
    if (type === "virtual") return 2;
    if (type === "other") return 3;
    return 4;
  };
  eligible.sort((a, b) => rank(a.device.type) - rank(b.device.type) || a.index - b.index);
  const selected = eligible[0];
  if (!selected) {
    const wanted = allowedVendors ? [...allowedVendors].join(" or ") : "a usable";
    return {
      index: null,
      device: null,
      reason: "no " + wanted + " Vulkan device was enumerated"
        + (options.excludeCpu ? " (CPU devices are excluded)" : ""),
    };
  }
  return { index: selected.index, device: selected.device, reason: null };
}

/** Stable human-readable vendor labels for reports and logs. */
export function gpuVendorLabel(device: { vendorId?: unknown; name?: unknown }): string {
  return classifyGpuVendor(device).toUpperCase();
}

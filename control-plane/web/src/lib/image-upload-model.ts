import type { CPUArchitecture, ImageFormat } from "@/types/api";

export const IMAGE_ARCHITECTURES: CPUArchitecture[] = ["x86_64", "arm64"];
export const IMAGE_DISK_FORMATS: ImageFormat[] = [
  "qcow2",
  "raw",
  "vmdk",
  "vhd",
  "vhdx",
];
export type ImageFormatChoice = ImageFormat | "auto";

/** Extensions that do not identify a format deliberately return auto. */
export function imageFormatFromURL(url: string): ImageFormatChoice {
  const match = url.match(/\.(qcow2|raw|vmdk|vhdx?)(\?|$)/i);
  return match ? (match[1].toLowerCase() as ImageFormat) : "auto";
}

export function isValidImageChecksum(value: string): boolean {
  return /^[a-f0-9]{64}$/i.test(value.trim());
}

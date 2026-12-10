import { getRuntimeConfig } from "@/lib/config";

export async function register() {
  if (process.env.NEXT_RUNTIME === "nodejs") {
    const config = getRuntimeConfig();
    if (process.env.NAS_STAGING_PRODUCT) {
      const { access, readFile, constants } = await import("node:fs/promises");
      const marker = await readFile(`${config.storage.uploadDir}/.nas-staging-product`, "utf8");
      if (marker.trim() !== process.env.NAS_STAGING_PRODUCT) throw new Error("The media mount belongs to a different staging product");
      await access(config.storage.uploadDir, constants.W_OK);
      await access("/app/data/mail", constants.W_OK);
    }
  }
}

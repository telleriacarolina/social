type AppUrlOptions = {
  allowVercelPreview?: boolean;
};

export function getAppUrl(options: AppUrlOptions = {}): string {
  if (options.allowVercelPreview && process.env.VERCEL_ENV === "preview") {
    const deploymentUrl = process.env.VERCEL_URL;

    if (!deploymentUrl) {
      throw new Error("Vercel Preview URL is not configured.");
    }

    // VERCEL_URL is a hostname without protocol or path.
    // Only allow Vercel-generated deployment hostnames.
    const previewUrl = new URL(`https://${deploymentUrl}`);

    if (
      previewUrl.protocol !== "https:" ||
      previewUrl.hostname !== deploymentUrl ||
      !previewUrl.hostname.endsWith(".vercel.app") ||
      previewUrl.port ||
      previewUrl.pathname !== "/" ||
      previewUrl.search ||
      previewUrl.hash ||
      previewUrl.username ||
      previewUrl.password
    ) {
      throw new Error("Vercel Preview URL is invalid.");
    }

    return previewUrl.origin;
  }

  const configuredUrl = process.env.NEXT_PUBLIC_APP_URL;

  if (!configuredUrl) {
    throw new Error("Application URL is not configured.");
  }

  const url = new URL(configuredUrl);

  if (url.username || url.password) {
    throw new Error("Application URL must not contain credentials.");
  }

  const isHttps = url.protocol === "https:";
  const isLocalHttp =
    url.protocol === "http:" &&
    (url.hostname === "localhost" || url.hostname === "127.0.0.1");

  if (!isHttps && !isLocalHttp) {
    throw new Error("Application URL must use HTTPS.");
  }

  return url.origin;
}

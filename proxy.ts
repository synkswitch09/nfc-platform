import { NextResponse, type NextRequest } from "next/server";
import { currentAppEnvironment } from "@/lib/config";
import { getClientIp } from "@/lib/http";
import { rateLimit } from "@/lib/rate-limit";
import { isAssistantHost } from "@/lib/assistants/config";
import { assistantMetaCsp } from "@/lib/assistants/meta/csp";
import { localeCookieName } from "@/lib/i18n";

export async function proxy(request: NextRequest) {
  const assistantHost = isAssistantHost(request.headers.get("host"));
  const nasProduct = process.env.NAS_STAGING_PRODUCT;
  if (nasProduct) {
    const pathname = request.nextUrl.pathname;
    const health = ["/api/health/live", "/api/health/ready"].includes(pathname);
    const localHealth = health && request.headers.get("host") === "127.0.0.1:3000";
    const canonicalHost = new URL(process.env.APP_URL!).host;
    const assistantRoute = pathname === "/assistant-widget.js" || pathname.startsWith("/api/assistants/");
    const assistantApi = /^\/api\/assistants\/(auth|workspaces|chat)(\/|$)/.test(pathname);
    const assistantExternal = /^\/api\/assistants\/workspaces\/[^/]+\/(meta|telegram|voice|growth)(\/|$)/.test(pathname);
    const commerceExternal = /^\/api\/(checkout|stripe|shippit|integrations|print-agent|analytics)(\/|$)|^\/api\/admin\/(etsy|stores)(\/|$)|^\/api\/auth\/oauth(\/|$)|^\/admin\/platform(\/|$)|^\/api\/admin\/.*\/shippit(\/|$)/.test(pathname);
    const kosykinNfc = nasProduct === "kosykin" && /^\/(t|activate|api\/tags|admin\/tags|api\/admin\/tags|dashboard\/tags)(\/|$)/.test(pathname);
    if (!localHealth && (request.headers.get("host") !== canonicalHost || assistantHost !== (nasProduct === "assistant"))) return new NextResponse("Not found", { status: 404 });
    if ((!assistantHost && assistantRoute) || (assistantHost && pathname.startsWith("/api/") && !health && (!assistantApi || assistantExternal)) || commerceExternal || kosykinNfc) return new NextResponse("Not found", { status: 404 });
  }
  if (!assistantHost && request.nextUrl.pathname.startsWith("/assistant-portal")) return new NextResponse("Not found", { status: 404 });
  if (assistantHost && request.nextUrl.pathname.startsWith("/api/") && !request.nextUrl.pathname.startsWith("/api/assistants/") && !request.nextUrl.pathname.startsWith("/api/health/")) return new NextResponse("Not found", { status: 404 });
  const previewMode = currentAppEnvironment() === "production" && process.env.PRODUCTION_PREVIEW_MODE === "true";
  if (previewMode && !["GET", "HEAD", "OPTIONS"].includes(request.method)) {
    return NextResponse.json({ error: "This store is not accepting changes or orders yet" }, { status: 503, headers: { "X-Robots-Tag": "noindex, nofollow, noarchive" } });
  }
  if (previewMode && request.nextUrl.pathname.startsWith("/api/") && !request.nextUrl.pathname.startsWith("/api/health/") && !request.nextUrl.pathname.startsWith("/api/media/")) {
    return NextResponse.json({ error: "This service is unavailable before launch" }, { status: 503, headers: { "X-Robots-Tag": "noindex, nofollow, noarchive" } });
  }
  if (request.nextUrl.pathname.startsWith("/api/admin/") && !["GET", "HEAD", "OPTIONS"].includes(request.method)) {
    const limit = await rateLimit("admin-api", getClientIp(request), 600, 15 * 60_000);
    if (!limit.allowed) return NextResponse.json({ error: "Too many administrative requests" }, { status: 429 });
  }
  const incomingRequestId = request.headers.get("x-request-id");
  const requestId = incomingRequestId && /^[A-Za-z0-9_-]{8,64}$/.test(incomingRequestId) ? incomingRequestId : crypto.randomUUID();
  const requestHeaders = new Headers(request.headers); requestHeaders.set("x-request-id", requestId); requestHeaders.set("x-admin-path", request.nextUrl.pathname); requestHeaders.set("x-admin-method", request.method);
  requestHeaders.set("x-assistant-surface", assistantHost ? "portal" : "store");
  const requestedLocale = request.nextUrl.searchParams.get("locale");
  const rememberedLocale = request.cookies.get(localeCookieName)?.value;
  const locale = requestedLocale && /^[A-Za-z]{2,3}(?:-[A-Za-z0-9]{2,8})?$/.test(requestedLocale) ? requestedLocale : rememberedLocale;
  if (locale) requestHeaders.set("x-store-locale", locale);
  const portalPage = assistantHost && !request.nextUrl.pathname.startsWith("/assistant-portal") && !request.nextUrl.pathname.startsWith("/api/") && !request.nextUrl.pathname.startsWith("/_next/") && !["/robots.txt", "/sitemap.xml", "/favicon.ico", "/assistant-widget.js"].includes(request.nextUrl.pathname);
  const destination = new URL(request.url);
  // Keep the internal origin: replacing it with the public Host behind Azure
  // ingress retains port 3000 and turns this into an external proxy request.
  // The original Host is preserved in requestHeaders for portal selection.
  destination.pathname = `/assistant-portal${request.nextUrl.pathname === "/" ? "" : request.nextUrl.pathname}`;
  const response = portalPage ? NextResponse.rewrite(destination, { request: { headers: requestHeaders } }) : NextResponse.next({ request: { headers: requestHeaders } });
  if (requestedLocale && locale === requestedLocale) response.cookies.set(localeCookieName, requestedLocale, { path: "/", maxAge: 31_536_000, sameSite: "lax" });
  if(assistantHost)response.headers.set("Content-Security-Policy",assistantMetaCsp());
  response.headers.set("x-request-id", requestId);
  if (currentAppEnvironment() !== "production" || previewMode) response.headers.set("X-Robots-Tag", "noindex, nofollow, noarchive");
  response.headers.set("X-Content-Type-Options", "nosniff");
  return response;
}

export const config = { matcher: "/((?!_next/static|_next/image|favicon.ico).*)" };

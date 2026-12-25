// Default downloads follow main; ?version=v5.2 selects the fixed v5.2 Git tag.
export default {
  async fetch(request) {
    const headers = {
      "content-type": "text/plain; charset=utf-8",
      "cache-control": "no-store",
      "x-content-type-options": "nosniff"
    };
    if (request.method !== "GET" && request.method !== "HEAD") {
      return new Response("Method not allowed", {
        status: 405, headers: { ...headers, allow: "GET, HEAD" }
      });
    }
    const url = new URL(request.url);
    const path = url.pathname.replace(/\/+$/, "") || "/";
    const routes = {
      "/": "install.sh",
      "/install": "install.sh",
      "/install.sh": "install.sh",
      "/uninstall": "uninstall.sh",
      "/un": "uninstall.sh",
      "/uninstall.sh": "uninstall.sh"
    };
    // Prevent unexpected paths (e.g. favicon.ico or a typo) from serving an installer.
    const targetFile = Object.hasOwn(routes, path) ? routes[path] : undefined;
    if (!targetFile) {
      return new Response("Not found", { status: 404, headers });
    }
    if (url.searchParams.getAll("version").length > 1) {
      return new Response("Specify version only once", { status: 400, headers });
    }
    const version = url.searchParams.get("version") ?? "latest";
    let ref = "main";
    if (version !== "latest") {
      if (!/^v?\d+\.\d+(?:\.\d+)?$/.test(version)) {
        return new Response("Use version=latest or a release such as version=v5.2", {
          status: 400, headers
        });
      }
      ref = version.startsWith("v") ? version : "v" + version;
    }
    headers["x-script-ref"] = ref;
    try {
      const githubUrl = `https://raw.githubusercontent.com/goodpcb/sci/${ref}/${targetFile}`;
      const upstream = await fetch(githubUrl, {
        method: request.method,
        signal: AbortSignal.timeout(30000),
        headers: { "cache-control": "no-cache" }
      });
      if (!upstream.ok) {
        return new Response(`Error fetching ${targetFile}: HTTP ${upstream.status}`, {
          status: upstream.status, headers
        });
      }
      return new Response(request.method === "HEAD" ? null : upstream.body, {
        status: 200, headers
      });
    } catch (error) {
      console.error(JSON.stringify({ event: "script_fetch_failed", ref, file: targetFile }));
      return new Response("GitHub upstream unavailable; please retry later", {
        status: 502, headers
      });
    }
  }
};

// Static files in public/ are served first. This only handles the paths that aren't files.
const RELEASES = "https://github.com/Yeshwanthyk/speakeasy/releases";

// GitHub redirects /releases/latest to /releases/tag/<tag>. The zip is named after the tag.
async function latestZip() {
  const response = await fetch(`${RELEASES}/latest`, { redirect: "manual", cf: { cacheTtl: 300 } });
  const tag = response.headers.get("location")?.match(/\/releases\/tag\/(v[\d.]+)$/)?.[1];
  return tag ? `${RELEASES}/download/${tag}/Speakeasy-${tag}.zip` : `${RELEASES}/latest`;
}

export default {
  async fetch(request) {
    if (new URL(request.url).pathname !== "/download") return new Response("Not found", { status: 404 });
    const url = await latestZip().catch(() => `${RELEASES}/latest`);
    return new Response(null, { status: 302, headers: { location: url, "cache-control": "no-store" } });
  },
};

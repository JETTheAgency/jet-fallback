// The emergency page, served by Cloudflare on the site's own address.
// It only runs while scripts/failover.ps1 has a route pointing at it. Same index.html,
// logo and photo as the Vercel copy, with the images built in so one request is enough.
import html from "./index.html";
import logo from "./logo.svg";
import puppy from "./puppy.jpg";

const b64 = (bytes) => {
  let s = "";
  for (const b of bytes) s += String.fromCharCode(b);
  return btoa(s);
};
const page = html
  .replace('src="/logo.svg"', `src="data:image/svg+xml;base64,${b64(new TextEncoder().encode(logo))}"`)
  .replace('src="/puppy.jpg"', `src="data:image/jpeg;base64,${b64(new Uint8Array(puppy))}"`);

// WordPress admin and its files still go to the real server, so the site can be fixed
// while visitors see the page.
const REPAIR = /^\/(wp-admin|wp-json|wp-content|wp-includes|wp-login\.php)(\/|$)/;

export default {
  async fetch(request) {
    if (REPAIR.test(new URL(request.url).pathname)) return fetch(request);
    // 503 tells Google "temporary, come back", and keeps the uptime monitor honest:
    // the real site is still down while this page is up.
    return new Response(request.method === "HEAD" ? null : page, {
      status: 503,
      headers: {
        "content-type": "text/html; charset=utf-8",
        "cache-control": "no-store",
        "retry-after": "600",
        "x-jet-outage-page": "on",
      },
    });
  },
};

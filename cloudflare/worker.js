// The emergency page, served by Cloudflare on the site's own address.
// It only runs while scripts/failover.ps1 has a route pointing at it. Same index.html,
// logo and photo as the Vercel copy, with the images built in so one request is enough.
import html from "./index.html";
import logo from "./logo.svg";
import puppy from "./puppy.jpg";
import exhibitsHtml from "./exhibits.html";
import exhibitsLogo from "./exhibits-logo.png";

const b64 = (bytes) => {
  let s = "";
  for (const b of bytes) s += String.fromCharCode(b);
  return btoa(s);
};
const photo = `src="data:image/jpeg;base64,${b64(new Uint8Array(puppy))}"`;
const page = html
  .replace('src="/logo.svg"', `src="data:image/svg+xml;base64,${b64(new TextEncoder().encode(logo))}"`)
  .replace('src="/puppy.jpg"', photo);
// jetexhibits.com is its own brand, and its outage may be a bad update rather than the host.
const exhibitsPage = exhibitsHtml
  .replace('src="/exhibits-logo.png"', `src="data:image/png;base64,${b64(new Uint8Array(exhibitsLogo))}"`)
  .replace('src="/puppy.jpg"', photo);

// WordPress admin and its files still go to the real server, so the site can be fixed
// while visitors see the page. jetexhibits.com is not WordPress, so nothing there passes through.
const REPAIR = /^\/(wp-admin|wp-json|wp-content|wp-includes|wp-login\.php)(\/|$)/;

export default {
  async fetch(request) {
    const url = new URL(request.url);
    const exhibits = /(^|\.)jetexhibits\.com$/.test(url.hostname);
    if (!exhibits && REPAIR.test(url.pathname)) return fetch(request);
    // 503 tells Google "temporary, come back", and keeps the uptime monitor honest:
    // the real site is still down while this page is up.
    return new Response(request.method === "HEAD" ? null : exhibits ? exhibitsPage : page, {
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

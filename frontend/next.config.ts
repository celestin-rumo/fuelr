import type { NextConfig } from "next";
import createNextIntlPlugin from "next-intl/plugin";

const withNextIntl = createNextIntlPlugin();

const nextConfig: NextConfig = {
  /**
   * Only the production image asks for it (Dockerfile.prod): the server then
   * ships with the few files it really loads instead of the whole
   * node_modules. `next start` (e2e, local) is unchanged.
   */
  output: process.env.NEXT_OUTPUT === "standalone" ? "standalone" : undefined,

  /**
   * The e2e suite builds and serves its own copy of the app while the dev
   * container is still running from the same bind mount. Sharing one `.next`
   * means the production build wipes the dev server's chunks under it: the
   * page still renders server-side, every script 403s, React never hydrates,
   * and the whole app becomes unclickable with nothing in the terminal to say
   * so. The e2e run sets this to a directory of its own.
   */
  distDir: process.env.NEXT_DIST_DIR ?? ".next",

  /**
   * Read by the service worker registration, which puts it on the script URL.
   * A changed URL is what makes the browser install a new worker on a new
   * release, and the new worker is what drops the previous build's caches.
   * Inlined at build time, so a redeploy of the same image keeps its value.
   */
  env: {
    NEXT_PUBLIC_BUILD_ID: process.env.BUILD_ID ?? String(Date.now()),
  },
};

export default withNextIntl(nextConfig);

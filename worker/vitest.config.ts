import { cloudflareTest } from "@cloudflare/vitest-plugin";
import { defineConfig } from "vitest/config";

// Tests run inside workerd with the real Durable Object binding from wrangler.jsonc, all
// local: no remote bindings, no account, no network. The token below exists only for the
// tests (they read it back as env.FOKUS_SYNC_TOKEN); it is not, and must not become, the
// deployed FOKUS_SYNC_TOKEN.
const TEST_TOKEN = "test-only-token-0123456789abcdefghijklmnopqrstuvwxyz";

export default defineConfig({
    plugins: [
        cloudflareTest({
            wrangler: { configPath: "./wrangler.jsonc" },
            remoteBindings: false,
            miniflare: {
                bindings: { FOKUS_SYNC_TOKEN: TEST_TOKEN },
            },
        }),
    ],
});

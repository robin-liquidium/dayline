import { bindings, defineConfig, exports } from "cf/config";

export default defineConfig({
  worker: {
    name: "dayline-website",
    compatibilityDate: "2026-07-18",
    compatibilityFlags: ["nodejs_compat"],
    entrypoint: "src/worker.ts",
    previewUrls: true,
    observability: {
      enabled: true,
    },
    assets: {
      notFoundHandling: "404-page",
      runWorkerFirst: ["/api/*"],
    },
    domains: ["dayline.robin.build"],
    env: {
      FEEDBACK_RATE_LIMIT: bindings.rateLimit({
        namespace: "81080402",
        simple: {
          limit: 2,
          period: 60,
        },
      }),
      ASSETS: bindings.assets(),
    },
    exports: {
      FeedbackAttachmentStore: exports.durableObject({
        storage: "sqlite",
      }),
      FeedbackRateLimiter: exports.durableObject({
        storage: "sqlite",
      }),
    },
  },
});

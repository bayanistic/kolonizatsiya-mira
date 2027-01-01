import { PRODUCT_NAME } from "@kolonizatsiya/shared";
let stopping = false;
function shutdown(signal: string): void { if (stopping) return; stopping = true; process.stdout.write("[worker] shutdown requested: " + signal + "\n"); }
process.on("SIGINT", () => shutdown("SIGINT"));
process.on("SIGTERM", () => shutdown("SIGTERM"));
process.stdout.write("[worker] " + PRODUCT_NAME + " worker started\n");
process.stdout.write("[worker] scheduler intentionally idle; no game jobs registered\n");
const keepAlive = setInterval(() => { if (stopping) { clearInterval(keepAlive); process.exit(0); } }, 250);

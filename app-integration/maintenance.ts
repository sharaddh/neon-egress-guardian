import { Request, Response, NextFunction } from "express";
import { MAINTENANCE_MODE, MAINTENANCE_RETRY_AFTER } from "../config";
import { logger } from "../utils/logger";

/**
 * Endpoints that must keep responding while the app is in maintenance mode.
 * Render and the cutover job poll these to decide whether a deploy is healthy.
 */
const ALWAYS_ALLOWED = new Set(["/api/health", "/api/ready"]);

function pathOf(req: Request): string {
  const raw = (req.originalUrl || req.url || "").split("?")[0];
  if (!raw) return "/";
  return raw.length > 1 ? raw.replace(/\/+$/, "") : raw;
}

/**
 * Rejects API traffic with 503 while a database cutover is in progress.
 *
 * Controlled by `MAINTENANCE_MODE=1|true|yes|on`. Static assets and the SPA
 * shell are not mounted here, so the login screen still loads; only data
 * calls fail fast with an explicit, retryable error.
 */
export function maintenance(req: Request, res: Response, next: NextFunction): void {
  if (!MAINTENANCE_MODE) {
    next();
    return;
  }

  const path = pathOf(req);
  if (ALWAYS_ALLOWED.has(path)) {
    next();
    return;
  }

  logger.warn("Request rejected: maintenance mode", { method: req.method, path });

  res.setHeader("Retry-After", String(MAINTENANCE_RETRY_AFTER));
  res.setHeader("Cache-Control", "no-store");
  res.status(503).json({
    success: false,
    code: "MAINTENANCE",
    message:
      "The system is briefly paused while the database is being moved. Please try again in a couple of minutes.",
    retryAfterSeconds: MAINTENANCE_RETRY_AFTER,
  });
}

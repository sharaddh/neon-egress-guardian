import { describe, it, expect, vi, beforeEach } from "vitest";
import type { Request, Response } from "express";

const state = { enabled: true, retry: 120 };

vi.mock("../config", () => ({
  get MAINTENANCE_MODE() {
    return state.enabled;
  },
  get MAINTENANCE_RETRY_AFTER() {
    return state.retry;
  },
}));

vi.mock("../utils/logger", () => ({
  logger: { debug: vi.fn(), info: vi.fn(), warn: vi.fn(), error: vi.fn() },
}));

import { maintenance } from "./maintenance";

function makeRes() {
  const res = {
    statusCode: 200,
    headers: {} as Record<string, string>,
    body: undefined as unknown,
    setHeader(key: string, value: string) {
      res.headers[key] = value;
      return res;
    },
    status(code: number) {
      res.statusCode = code;
      return res;
    },
    json(payload: unknown) {
      res.body = payload;
      return res;
    },
  };
  return res;
}

function makeReq(url: string): Request {
  return { originalUrl: url, url, method: "GET", path: url } as unknown as Request;
}

describe("maintenance", () => {
  beforeEach(() => {
    state.enabled = true;
    state.retry = 120;
  });

  it("passes everything through when maintenance is off", () => {
    state.enabled = false;
    const next = vi.fn();
    maintenance(makeReq("/api/bills"), makeRes() as unknown as Response, next);
    expect(next).toHaveBeenCalledTimes(1);
  });

  it("returns a retryable 503 for API traffic when enabled", () => {
    const next = vi.fn();
    const res = makeRes();

    maintenance(makeReq("/api/bills?limit=10"), res as unknown as Response, next);

    expect(next).not.toHaveBeenCalled();
    expect(res.statusCode).toBe(503);
    expect(res.headers["Retry-After"]).toBe("120");
    expect(res.body).toMatchObject({ success: false, code: "MAINTENANCE", retryAfterSeconds: 120 });
  });

  it("always allows health and readiness probes", () => {
    for (const url of ["/api/health", "/api/ready", "/api/ready/"]) {
      const next = vi.fn();
      maintenance(makeReq(url), makeRes() as unknown as Response, next);
      expect(next).toHaveBeenCalledTimes(1);
    }
  });
});

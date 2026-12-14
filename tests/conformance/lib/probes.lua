-- Probe tools and the readiness handshake for the conformance harness.
--
-- `run.sh` boots a throwaway `nvim --headless`, then waits for
-- `$AGENT_NVIM_CONFORMANCE_DIR/ready.json` and takes the server URL from it
-- (the port is kernel-assigned, so nothing else is reliable).
--
-- Registration is deferred: plugin startup registers the built-in tools on a
-- short timer and resets the registry, so tools added before that would be
-- dropped.

local dir = vim.env.AGENT_NVIM_CONFORMANCE_DIR
if dir == nil or dir == "" then
  error("AGENT_NVIM_CONFORMANCE_DIR must be set")
end

local stop_ms = tonumber(vim.env.AGENT_NVIM_CONFORMANCE_STOP_MS or "0") or 0

local function read_json(path)
  local fh = assert(io.open(path, "r"))
  local data = fh:read("*a")
  fh:close()
  return vim.json.decode(data)
end

vim.defer_fn(function()
  local registry = require("agent-nvim.mcp.registry")
  local mrtr = require("agent-nvim.mcp.mrtr")
  local review = require("agent-nvim.review")
  local sampling = require("agent-nvim.mcp.sampling")

  local no_args = { type = "object", properties = {} }

  -- subscriptions/progress suite: emits two progress notifications and
  -- resolves, so the result rides the same stream.
  registry.register("test_progress", {
    description = "Conformance probe: emit two progress notifications",
    inputSchema = no_args,
    async = true,
  }, function(_args, resolve, progress_fn)
    if progress_fn then
      progress_fn("step 1")
      progress_fn("step 2")
    end
    resolve("progress-done")
  end)

  -- MRTR suite: ask the client to approve something (elicitation round trip).
  registry.register("test_input", {
    description = "Conformance probe: ask the client to approve something",
    inputSchema = { type = "object", properties = { note = { type = "string" } } },
    async = true,
  }, function(args, resolve, _progress_fn, ctx)
    local decision, reason = review.decision_from_responses(ctx and ctx.input_responses, "review")
    if decision then
      resolve("DECISION=" .. decision .. (reason and (" REASON=" .. reason) or ""))
      return
    end
    if not mrtr.request(ctx, { review = review.approval_request("Probe " .. tostring(args.note or "")) }) then
      resolve("NO_MRTR")
    end
  end)

  -- MRTR suite: hand out a requestState that is already expired.
  registry.register("test_expired", {
    description = "Conformance probe: issue an expired requestState",
    inputSchema = no_args,
    async = true,
  }, function(_args, resolve, _progress_fn, ctx)
    if not mrtr.request(ctx, { review = review.approval_request("Expired probe") }, { ttl_ms = -1000 }) then
      resolve("NO_MRTR")
    end
  end)

  -- MRTR suite: sampling/createMessage round trip (answer key "answer").
  registry.register("test_sample", {
    description = "Conformance probe: ask the client for a completion",
    inputSchema = no_args,
    async = true,
  }, function(_args, resolve, _progress_fn, ctx)
    local answer = mrtr.response(ctx, "answer")
    if answer then
      local content = type(answer.content) == "table" and answer.content or {}
      resolve("SAMPLE=" .. tostring(content.text or ""))
      return
    end
    local request = sampling.input_request({
      messages = { { role = "user", content = { type = "text", text = "Say hi" } } },
      systemPrompt = "conformance probe",
      maxTokens = 32,
    })
    if not mrtr.request(ctx, { answer = request }) then
      resolve("NO_MRTR")
    end
  end)

  local lockfile = require("agent-nvim.lockfile")
  local path = lockfile.path()
  local info = path and vim.fn.filereadable(path) == 1 and read_json(path) or {}
  local out = assert(io.open(dir .. "/ready.json", "w"))
  out:write(vim.json.encode({
    url = info.url,
    token = info.authToken or require("agent-nvim.server").auth_token(),
    pid = vim.fn.getpid(),
  }))
  out:close()

  if stop_ms > 500 then
    vim.defer_fn(function()
      require("agent-nvim").stop()
    end, stop_ms)
  end
end, 400)

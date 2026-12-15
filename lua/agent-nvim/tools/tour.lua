local registry = require("agent-nvim.mcp.registry")

registry.register("tour_start", {
  annotations = {
    title = "Start Interactive Code Tour",
    readOnlyHint = false,
    destructiveHint = false,
    idempotentHint = true,
    openWorldHint = false,
  },
  description = "Launch an interactive, zero-latency code walkthrough or PR review tour in Neovim. Author all logical stops in one call — Neovim jumps between files, highlights line ranges, renders inline annotations, and displays a floating narration card as the user navigates locally with ]t / [t (no LLM round-trip per stop).",
  inputSchema = {
    type = "object",
    properties = {
      title = {
        type = "string",
        description = "Short title for the tour (e.g. 'Auth Middleware Refactor')",
      },
      summary = {
        type = "string",
        description = "Optional closing/verdict markdown shown when the user advances past the final stop",
      },
      base_ref = {
        type = "string",
        description = "Optional git ref this tour is comparing against (e.g. 'main')",
      },
      review_id = {
        type = "string",
        description = "Optional agent-nvim review ID to attach this tour to for follow-up chat context",
      },
      stops = {
        type = "array",
        description = "Ordered list of tour stops telling a logical story through the code",
        items = {
          type = "object",
          properties = {
            title = {
              type = "string",
              description = "Short heading for this stop",
            },
            file = {
              type = "string",
              description = "File path (relative to workspace or absolute)",
            },
            start_line = {
              type = "integer",
              description = "1-indexed start line of the code range to highlight",
            },
            end_line = {
              type = "integer",
              description = "Optional 1-indexed end line of the code range (defaults to start_line)",
            },
            narration = {
              type = "string",
              description = "Concise markdown commentary explaining what this stop does and why it matters",
            },
            annotations = {
              type = "array",
              description = "Optional inline virtual-text callouts attached to specific lines",
              items = {
                type = "object",
                properties = {
                  line = { type = "integer", description = "1-indexed line number for the annotation" },
                  text = { type = "string", description = "Short annotation text" },
                  kind = {
                    type = "string",
                    enum = { "note", "warn", "question" },
                    description = "Visual style: 'note' (default), 'warn', or 'question'",
                  },
                },
                required = { "line", "text" },
              },
            },
          },
          required = { "file", "start_line", "narration" },
        },
      },
    },
    required = { "stops" },
  },
}, function(args)
  local tour = require("agent-nvim.tour")
  local res, err = tour.start(args)
  if not res then
    return nil, err or "Failed to start tour"
  end
  return string.format(
    "Tour started: '%s' (%d stops, currently at Stop 1: %s). User can navigate locally with ]t / [t, pick stops with :AgentTourList, or ask questions with :AgentTourAsk.",
    res.title,
    res.total_stops,
    res.file
  )
end)

registry.register("tour_status", {
  annotations = {
    title = "Get Active Tour Status",
    readOnlyHint = true,
    destructiveHint = false,
    idempotentHint = true,
    openWorldHint = false,
  },
  description = "Return the currently active Neovim code tour and which stop the user is viewing, or report that no tour is active.",
  inputSchema = {
    type = "object",
    properties = vim.empty_dict(),
  },
}, function()
  local status = require("agent-nvim.tour").status()
  if not status then
    return "No active code tour."
  end
  local stop = status.stop or {}
  local range = (stop.end_line and stop.end_line > (stop.start_line or 1))
      and string.format("%s:%d-%d", stop.file or "", stop.start_line or 1, stop.end_line)
    or string.format("%s:%d", stop.file or "", stop.start_line or 1)
  return string.format(
    "Active tour: '%s' — Stop %d/%d: %s (%s)%s",
    status.title,
    status.index,
    status.total,
    stop.title or "",
    range,
    status.showing_summary and " [viewing summary]" or ""
  )
end)

registry.register("tour_close", {
  annotations = {
    title = "Close Active Code Tour",
    readOnlyHint = false,
    destructiveHint = false,
    idempotentHint = true,
    openWorldHint = false,
  },
  description = "Close the currently active Neovim code tour, clearing highlights and the narration card.",
  inputSchema = {
    type = "object",
    properties = vim.empty_dict(),
  },
}, function()
  local tour = require("agent-nvim.tour")
  if not tour.status() then
    return "No active code tour."
  end
  tour.close()
  return "Closed active code tour."
end)

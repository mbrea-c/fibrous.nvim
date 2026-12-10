local M = { generic = { "sans-serif", "serif", "monospace" } }
local fc_match = vim.api.nvim_get_runtime_file("bin/fibrous-typeset-fc-match", false)[1] or "fc-match"
local mac_families = {
  ["sans-serif"] = { "Helvetica Neue", "Helvetica", "Arial" },
  serif = { "Times", "Times New Roman", "Georgia" },
  monospace = { "Menlo", "Monaco", "Courier New" },
}
local fallback = {
  ["sans-serif"] = {
    "Helvetica Neue",
    "Segoe UI",
    "Noto Sans",
    "DejaVu Sans",
    "Liberation Sans",
    "Arial",
    "FreeSans",
  },
  serif = { "Libertinus Serif", "Times New Roman", "Noto Serif", "DejaVu Serif", "Liberation Serif" },
  monospace = { "DejaVu Sans Mono", "Menlo", "Consolas", "Liberation Mono" },
}

local cached, pending
local function lines(argv, done)
  local ok = pcall(
    vim.system,
    argv,
    { text = true },
    vim.schedule_wrap(function(out)
      done(out.code == 0 and vim.split(out.stdout, "\n", { plain = true, trimempty = true }) or {})
    end)
  )
  if not ok then
    done({})
  end
end

local function publish(families, matches)
  if families then
    cached = { families, matches }
  end
  local listeners = pending
  pending = nil
  for _, notify in ipairs(listeners) do
    notify(families, matches)
  end
end

-- Fontconfig may return several names for one face. Keep the spelling Typst
-- actually exposes, including when a patched font has a shortened family name.
function M.load(typst, done)
  if cached then
    return done(cached[1], cached[2])
  end
  if pending then
    pending[#pending + 1] = done
    return
  end
  pending = { done }
  lines({ typst, "fonts" }, function(families)
    if #families == 0 then
      return publish(nil, nil)
    end
    local available, matches = {}, {}
    for _, family in ipairs(families) do
      available[family:lower()] = family
    end
    local mac = vim.fn.has("mac") == 1
    local use_fontconfig = not mac and vim.fn.executable(fc_match) == 1
    local remaining = #M.generic
    for _, alias in ipairs(M.generic) do
      local function resolve(preferred)
        vim.list_extend(preferred, fallback[alias])
        for _, name in ipairs(preferred) do
          if available[name:lower()] then
            matches[alias] = available[name:lower()]
            break
          end
        end
        remaining = remaining - 1
        if remaining == 0 then
          publish(families, matches)
        end
      end
      if use_fontconfig then
        lines({ fc_match, "--format", "%{[]family{%{family}\\n}}", "--", alias }, resolve)
      else
        resolve(mac and vim.list_slice(mac_families[alias]) or {})
      end
    end
  end)
end

return M

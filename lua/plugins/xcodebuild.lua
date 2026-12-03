local progress_handle
local bss_progress_handle
local resolve_pkg_job

local resolve_pkg_bufnr = nil

local function get_or_create_resolve_buf()
  if resolve_pkg_bufnr and vim.api.nvim_buf_is_valid(resolve_pkg_bufnr) then
    return resolve_pkg_bufnr
  end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].filetype = "xcodebuildlog"
  vim.bo[buf].bufhidden = "hide"
  vim.api.nvim_buf_set_name(buf, "Resolve Package Dependencies")
  resolve_pkg_bufnr = buf
  return buf
end

local function open_resolve_buf()
  local buf = get_or_create_resolve_buf()
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_buf(win) == buf then
      vim.api.nvim_set_current_win(win)
      return
    end
  end
  vim.cmd("botright 15split")
  vim.api.nvim_win_set_buf(0, buf)
  vim.wo[0].wrap = false
  vim.wo[0].number = false
  vim.wo[0].relativenumber = false
  vim.keymap.set("n", "q", "<cmd>close<cr>", { buffer = buf, silent = true })
end

local function resolve_package_dependencies()
  if resolve_pkg_job then
    vim.fn.jobstop(resolve_pkg_job)
    resolve_pkg_job = nil
  end

  local settings = require("xcodebuild.project.config").settings
  local project_file = settings.projectFile or settings.xcodeproj

  if not project_file then
    vim.notify(
      "xcodebuild: no project file in settings. Run XcodebuildSelectProject first.",
      vim.log.levels.ERROR
    )
    return
  end

  local cwd = settings.workingDirectory or vim.fn.fnamemodify(project_file, ":h")
  local derived = cwd .. "/.nvim/DerivedData"

  local args = {
    "xcodebuild",
    "-resolvePackageDependencies",
    "-project", project_file,
    "-derivedDataPath", derived,
  }

  local scheme = settings.scheme
  if scheme then
    vim.list_extend(args, { "-scheme", scheme })
  end

  local buf = get_or_create_resolve_buf()
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
    "$ xcodebuild -resolvePackageDependencies",
    "  project: " .. project_file,
    "  scheme:  " .. (settings.scheme or "(none)"),
    string.rep("─", 60),
    "",
  })

  open_resolve_buf()

  local handle = require("fidget.progress").handle.create({
    title = "xcodebuild",
    message = "Resolving package dependencies…",
    lsp_client = { name = "xcodebuild.nvim" },
  })

  local function append_lines(data)
    if not vim.api.nvim_buf_is_valid(buf) then return end
    vim.bo[buf].modifiable = true
    local count = vim.api.nvim_buf_line_count(buf)
    vim.api.nvim_buf_set_lines(buf, count, count, false, data)
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_get_buf(win) == buf then
        vim.api.nvim_win_set_cursor(win, { vim.api.nvim_buf_line_count(buf), 0 })
      end
    end
  end

  resolve_pkg_job = vim.fn.jobstart(args, {
    cwd = cwd,
    stdout_buffered = false,
    stderr_buffered = false,
    on_stdout = function(_, data) append_lines(data) end,
    on_stderr = function(_, data) append_lines(data) end,
    on_exit = function(_, code)
      resolve_pkg_job = nil
      local summary = code == 0
        and "✓ Package dependencies resolved"
        or "✗ Resolution failed (exit " .. code .. ")"
      append_lines({ string.rep("─", 60), summary })
      handle.message = code == 0 and "Package dependencies resolved" or "Resolution failed (exit " .. code .. ")"
      handle:finish()
    end,
  })
end

local function run_build_server_config(scheme, cwd, on_exit)
  local settings = require("xcodebuild.project.config").settings
  local project_file = settings.projectFile or settings.xcodeproj

  if not project_file then
    vim.notify("xcode-build-server: no project file in xcodebuild.nvim settings. Run XcodebuildSelectProject first.", vim.log.levels.ERROR)
    if on_exit then on_exit(1) end
    return
  end

  local dir = vim.fn.fnamemodify(project_file, ":h")
  local name = vim.fn.fnamemodify(project_file, ":t:r")
  local standalone_workspace = dir .. "/" .. name .. ".xcworkspace"
  -- xcode-build-server only emits the workspace/project key reliably with -workspace.
  -- Prefer a standalone .xcworkspace next to the .xcodeproj; fall back to the
  -- embedded project.xcworkspace inside the .xcodeproj bundle (always present).
  local workspace
  if vim.fn.isdirectory(standalone_workspace) == 1 then
    workspace = standalone_workspace
  else
    workspace = project_file .. "/project.xcworkspace"
  end

  local args = { "xcode-build-server", "config", "-scheme", scheme, "-workspace", workspace, "--build_root", cwd .. "/.nvim/DerivedData" }
  -- Always run from the nvim cwd (repo root) so buildServer.json is written there,
  -- regardless of whether the .xcodeproj is in a subdirectory (e.g. WidgetToolkitDemo/).
  -- The workspace path is absolute, so cwd only affects output location.

  if bss_progress_handle then
    bss_progress_handle:cancel()
  end
  bss_progress_handle = require("fidget.progress").handle.create({
    title = "xcode-build-server",
    message = "Generating config for " .. scheme,
    lsp_client = { name = "xcodebuild.nvim" },
  })
  vim.fn.jobstart(args, {
    cwd = cwd,
    on_exit = function(_, code)
      if code == 0 then
        -- xcode-build-server config may resolve build_root from Xcode's global
        -- DerivedData instead of honoring --build_root. Patch the JSON to always
        -- point at the local .nvim/DerivedData so sourcekit-lsp finds the index.
        local bsj = cwd .. "/buildServer.json"
        local f = io.open(bsj, "r")
        if f then
          local content = f:read("*a")
          f:close()
          local ok, data = pcall(vim.json.decode, content)
          if ok and data then
            local expected = cwd .. "/.nvim/DerivedData"
            if data.build_root ~= expected then
              data.build_root = expected
              local out = io.open(bsj, "w")
              if out then
                out:write(vim.json.encode(data))
                out:close()
              end
            end
          end
        end
        require("xcodebuild.integrations.lsp").restart_sourcekit_lsp()
      end
      if bss_progress_handle then
        bss_progress_handle.message = code == 0 and "Done" or "Failed"
        bss_progress_handle:finish()
        bss_progress_handle = nil
      end
      if on_exit then on_exit(code) end
    end,
  })
end

-- xcodebuild.nvim caches productName/bundleId/appPath in .nvim/xcodebuild/settings.json
-- and refreshes them only on project/scheme selection, in a ~30 s background job that
-- build/run do not wait for (and that can fail silently). After setup_project.sh switches
-- the brand, builds then install the previous brand's .app. Stamp the cache with the
-- scheme, platform and project.pbxproj mtime it was computed for, and before any
-- build/run/test wait for a running refresh or start one if the stamp does not match.
local REFRESH_TIMEOUT_MS = 180000
local refresh_in_flight = false
local last_refresh_error = nil
local refresh_progress = nil

local function refresh_progress_message()
  local p = refresh_progress
  local elapsed = math.floor(((vim.uv or vim.loop).now() - p.started) / 1000)
  local msg = string.format("Reading build settings for '%s'… %ds", p.scheme, elapsed)
  if p.waiting then
    msg = msg .. " (" .. p.waiting .. " starts after)"
  end
  return msg
end

local function finish_refresh_progress(message)
  local p = refresh_progress
  if not p then
    return
  end
  refresh_progress = nil
  p.timer:stop()
  p.timer:close()
  p.handle.message = message
  p.handle:finish()
end

local function start_refresh_progress(scheme)
  finish_refresh_progress("Superseded")
  local ok, progress = pcall(require, "fidget.progress")
  if not ok then
    return
  end
  local uv = vim.uv or vim.loop
  local p = {
    scheme = tostring(scheme),
    started = uv.now(),
    timer = uv.new_timer(),
    handle = progress.handle.create({
      title = "Build settings",
      message = "Reading build settings for '" .. tostring(scheme) .. "'…",
      lsp_client = { name = "xcodebuild.nvim" },
    }),
  }
  refresh_progress = p
  p.timer:start(1000, 1000, vim.schedule_wrap(function()
    if refresh_progress == p then
      p.handle.message = refresh_progress_message()
    end
  end))
end

local function mark_refresh_waiting(action_name)
  if refresh_progress then
    refresh_progress.waiting = action_name
    refresh_progress.handle.message = refresh_progress_message()
  end
end

-- xcodebuild.nvim never calls back when -showBuildSettings fails, so watch the job
-- itself: on exit without a result, end the in-flight refresh and keep the reason.
local function track_build_settings_job(opts)
  local errors = {}
  local orig_stderr, orig_exit = opts.on_stderr, opts.on_exit
  opts = vim.tbl_extend("force", opts, {
    on_stderr = function(job, data, event)
      for _, line in ipairs(data or {}) do
        if line:match("error:") or line:match("[Ff]ailed") or line:match("depends on") then
          table.insert(errors, vim.trim(line))
        end
      end
      if orig_stderr then
        orig_stderr(job, data, event)
      end
    end,
    on_exit = function(job, code, event)
      if orig_exit then
        orig_exit(job, code, event)
      end
      vim.defer_fn(function()
        if refresh_in_flight then
          refresh_in_flight = false
          finish_refresh_progress("Failed")
          last_refresh_error = (#errors > 0 and table.concat(errors, "\n") or ("xcodebuild -showBuildSettings exited with code " .. code))
          vim.notify("xcodebuild: build settings refresh failed:\n" .. last_refresh_error, vim.log.levels.ERROR)
        end
      end, 1500)
    end,
  })
  return opts
end

local function pbxproj_mtime(settings)
  local xcodeproj = settings.xcodeproj or settings.projectFile
  if not xcodeproj or not xcodeproj:match("%.xcodeproj$") then
    return nil
  end
  local stat = (vim.uv or vim.loop).fs_stat(xcodeproj .. "/project.pbxproj")
  return stat and stat.mtime.sec or nil
end

local function settings_are_stale(settings)
  local mtime = pbxproj_mtime(settings)
  if not mtime then
    return false
  end
  return settings.pbxprojMtime ~= mtime
    or settings.settingsScheme ~= settings.scheme
    or settings.settingsPlatform ~= settings.platform
end

local function wrap_update_settings()
  local projectConfig = require("xcodebuild.project.config")
  local orig = projectConfig.update_settings

  projectConfig.update_settings = function(opts, callback)
    local settings = projectConfig.settings
    local scheme, platform = settings.scheme, settings.platform
    local mtime = pbxproj_mtime(settings)
    refresh_in_flight = true
    last_refresh_error = nil
    start_refresh_progress(scheme)

    orig(opts, function(...)
      refresh_in_flight = false
      local s = projectConfig.settings
      finish_refresh_progress("Done: " .. tostring(s.productName) .. " (" .. tostring(s.bundleId) .. ")")
      local fetched = not (opts and opts.skipIfSamePlatform)
      if fetched and s.scheme == scheme and s.platform == platform and s.productName then
        s.pbxprojMtime = mtime
        s.settingsScheme = scheme
        s.settingsPlatform = platform
        projectConfig.save_settings()
      end
      if callback then
        callback(...)
      end
    end)
  end
end

local function wait_for_refresh(on_done, on_timeout)
  local timer = (vim.uv or vim.loop).new_timer()
  local waited = 0
  timer:start(300, 300, vim.schedule_wrap(function()
    waited = waited + 300
    if not refresh_in_flight then
      timer:stop()
      timer:close()
      on_done()
    elseif waited >= REFRESH_TIMEOUT_MS then
      timer:stop()
      timer:close()
      refresh_in_flight = false
      on_timeout()
    end
  end))
end

local pending_action_label = nil

local function ensure_fresh_settings(orig_select_scheme, next_action, attempt)
  attempt = attempt or 1
  local projectConfig = require("xcodebuild.project.config")
  local settings = projectConfig.settings

  local function abort(msg)
    vim.notify("xcodebuild: " .. msg .. " Not building to avoid installing the wrong app.", vim.log.levels.ERROR)
  end

  if refresh_in_flight then
    mark_refresh_waiting(pending_action_label)
    return wait_for_refresh(function()
      ensure_fresh_settings(orig_select_scheme, next_action, attempt)
    end, function()
      abort("build settings refresh timed out.")
    end)
  end

  if not settings_are_stale(settings) then
    return next_action()
  end

  if attempt > 1 then
    return abort("could not refresh build settings for '" .. tostring(settings.scheme) .. "'.")
  end

  if last_refresh_error and attempt == 1 then
    vim.notify("xcodebuild: previous build settings refresh failed, retrying…", vim.log.levels.WARN)
  end

  require("xcodebuild.core.xcode").find_schemes(settings.xcodeproj, nil, function(schemes)
    local exists = vim.iter(schemes):any(function(s)
      return s.name == settings.scheme
    end)

    vim.schedule(function()
      if not exists then
        vim.notify(
          "xcodebuild: scheme '" .. tostring(settings.scheme) .. "' no longer exists. Pick a scheme.",
          vim.log.levels.WARN
        )
        orig_select_scheme(function()
          ensure_fresh_settings(orig_select_scheme, next_action, attempt + 1)
        end)
        return
      end

      projectConfig.update_settings({}, function()
        require("xcodebuild.broadcasting.events").project_settings_updated(projectConfig.settings)
      end)
      mark_refresh_waiting(pending_action_label)
      wait_for_refresh(function()
        ensure_fresh_settings(orig_select_scheme, next_action, attempt + 1)
      end, function()
        abort("build settings refresh timed out.")
      end)
    end)
  end)
end

local function wrap_actions_with_refresh()
  wrap_update_settings()
  local actions = require("xcodebuild.actions")
  local orig_select_scheme = actions.select_scheme
  local names = {
    "build",
    "build_and_run",
    "run",
    "clean_build",
    "build_for_testing",
    "run_tests",
    "run_target_tests",
    "run_class_tests",
    "run_nearest_test",
    "run_selected_tests",
    "run_failing_tests",
  }
  for _, name in ipairs(names) do
    local orig = actions[name]
    if type(orig) == "function" then
      actions[name] = function(...)
        local args = { ... }
        pending_action_label = name:gsub("_", " "):gsub("^%l", string.upper)
        ensure_fresh_settings(orig_select_scheme, function()
          orig(unpack(args))
        end)
      end
    end
  end
end

return {
  {
    "wojciech-kulik/xcodebuild.nvim",
    dependencies = {
      "nvim-telescope/telescope.nvim",
      "MunifTanjim/nui.nvim",
      "nvim-tree/nvim-web-devicons",
      "nvim-tree/nvim-tree.lua",
      "stevearc/oil.nvim",
      "nvim-treesitter/nvim-treesitter",
    },
    config = function()
      -- Patch vim.fn.jobstart to inject -derivedDataPath into every xcodebuild call.
      -- This covers build, test, get_build_settings, and showdestinations/showBuildSettings.
      local orig_jobstart = vim.fn.jobstart
      -- Named subcommands that accept -derivedDataPath
      local DERIVEDDATA_SUBCOMMANDS = {
        build = true,
        test = true,
        ["build-for-testing"] = true,
        ["test-without-building"] = true,
        archive = true,
      }
      vim.fn.jobstart = function(cmd, opts)
        if type(cmd) == "table" and cmd[1] == "xcodebuild" and not vim.tbl_contains(cmd, "-derivedDataPath") then
          local derived = vim.fn.getcwd() .. "/.nvim/DerivedData"
          local subcommand = cmd[2]
          local has_flag = vim.tbl_contains(cmd, "-showdestinations")
            or vim.tbl_contains(cmd, "-showBuildSettings")
          if (subcommand and DERIVEDDATA_SUBCOMMANDS[subcommand]) or has_flag then
            cmd = vim.list_extend(vim.deepcopy(cmd), { "-derivedDataPath", derived })
          end
        end
        if type(cmd) == "table" and cmd[1] == "xcodebuild" and vim.tbl_contains(cmd, "-showBuildSettings") and opts then
          opts = track_build_settings_job(opts)
        end
        return orig_jobstart(cmd, opts)
      end

      -- Patch get_build_settings to rewrite appPath/buildDir to local DerivedData path
      local xcode = require("xcodebuild.core.xcode")
      local orig_get_build_settings = xcode.get_build_settings

      xcode.get_build_settings = function(platform, projectFile, scheme, xcodeprojPath, callback)
        local cwd = vim.fn.getcwd()
        local derived = cwd .. "/.nvim/DerivedData"

        local wrapped_callback = function(result)
          if result and result.buildDir then
            local default = vim.fn.expand("~/Library/Developer/Xcode/DerivedData")
            result.buildDir = result.buildDir:gsub(vim.pesc(default) .. "/[^/]+", derived)
            if result.appPath then
              result.appPath = result.appPath:gsub(vim.pesc(default) .. "/[^/]+", derived)
            end
          end
          callback(result)
        end

        local ok, err = pcall(orig_get_build_settings, platform, projectFile, scheme, xcodeprojPath, wrapped_callback)
        if not ok then error(err) end
      end

      -- Must run before setup(): user commands capture the action functions at creation.
      wrap_actions_with_refresh()

      require("xcodebuild").setup({
        restore_on_start = true,
        auto_save = true,
        show_build_progress_bar = true,
        integrations = {
          pymobiledevice = {
            enabled = true,
          },
          xcode_build_server = {
            enabled = false,
          },
        },
        code_coverage = {
          enabled = true,
        },
        commands = {},
        logs = {
          auto_open_on_failed_build = false,
          notify = function(message, severity)
            local fidget = require("fidget")
            if progress_handle then
              progress_handle.message = message

              if not message:find("Loading") then
                progress_handle:finish()
                progress_handle = nil

                if vim.trim(message) ~= "" then
                  fidget.notify(message, severity)
                end
              end
            else
              fidget.notify(message, severity)
            end
          end,
          notify_progress = function(message)
            local progress = require("fidget.progress")

            if progress_handle then
              progress_handle.title = ""
              progress_handle.message = message
            else
              progress_handle = progress.handle.create({
                message = message,
                lsp_client = { name = "xcodebuild.nvim" },
              })
            end
          end,
        },
      })

      vim.api.nvim_create_autocmd("User", {
        pattern = "XcodebuildProjectSettingsUpdated",
        callback = function()
          local settings = require("xcodebuild.project.config").settings
          local scheme = settings.scheme
          if not scheme then return end

          -- Pre-populate buildDir with the local .nvim/DerivedData path so that
          -- device selection and package resolution work on first setup, before
          -- any build has been run (get_build_settings returns the global default
          -- path, which may not exist yet; we always want the local one).
          local cwd = vim.fn.getcwd()
          local expected_build_dir = cwd .. "/.nvim/DerivedData/Build/Products"
          if settings.buildDir ~= expected_build_dir then
            settings.buildDir = expected_build_dir
            require("xcodebuild.project.config").save_settings()
          end

          run_build_server_config(scheme, cwd)
        end,
      })

      vim.api.nvim_create_autocmd("User", {
        pattern = { "XcodebuildBuildFinished", "XcodebuildTestsFinished" },
        callback = function(event)
          if event.data.cancelled then return end
          if next(vim.fn.getqflist()) then
            require("trouble").open("quickfix")
          else
            require("trouble").close()
          end
        end,
      })
    end,
    keys = {
      { "<leader>xd", "<cmd>XcodebuildSelectDevice<cr>", desc = "Select Device/Simulator" },
      { "<leader>xp", "<cmd>XcodebuildSelectProject<cr>", desc = "Select Project" },
      { "<leader>xq", "<cmd>XcodebuildSelectScheme<cr>", desc = "Select Scheme" },
      {
        "<leader>xs",
        function()
          local scheme = require("xcodebuild.project.config").settings.scheme
          if not scheme then
            vim.notify("No scheme selected", vim.log.levels.WARN)
            return
          end
          run_build_server_config(scheme, vim.fn.getcwd(), function(code)
            if code ~= 0 then
              vim.notify("buildServer.json generation failed for: " .. scheme, vim.log.levels.ERROR)
            end
          end)
        end,
        desc = "Regenerate buildServer.json",
      },
      { "<leader>xb", "<cmd>XcodebuildBuild<cr>", desc = "Build Project" },
      { "<leader>xr", "<cmd>XcodebuildBuildRun<cr>", desc = "Build & Run" },
      { "<leader>xl", "<cmd>XcodebuildToggleLogs<cr>", desc = "Toggle xcodebuild Logs" },
      { "<leader>xc", "<cmd>XcodebuildToggleCodeCoverage<cr>", desc = "Toggle Code Coverage" },
      { "<leader>xR", resolve_package_dependencies, desc = "Resolve Package Dependencies" },
      {
        "<leader>xo",
        function()
          if not resolve_pkg_bufnr or not vim.api.nvim_buf_is_valid(resolve_pkg_bufnr) then
            vim.notify("No resolve output yet. Run <leader>xR first.", vim.log.levels.WARN)
            return
          end
          for _, win in ipairs(vim.api.nvim_list_wins()) do
            if vim.api.nvim_win_get_buf(win) == resolve_pkg_bufnr then
              vim.api.nvim_win_close(win, false)
              return
            end
          end
          open_resolve_buf()
        end,
        desc = "Toggle Resolve Output",
      },
      { "<leader>X", "<cmd>XcodebuildPicker<cr>", desc = "Show xcodebuild Actions" },
    },
  },
}

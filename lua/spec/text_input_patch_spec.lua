require 'busted.runner'()

-- Tests for patches/2-localsend-text-input.lua: received text goes into the
-- field that has focus, and the receiver stops when the field closes.

local SAVE_DIR = "/tmp/localsend_textinput"

local function patchPath()
    local spec_dir = debug.getinfo(1, "S").source:sub(2):match("(.*/)") or "./"
    return spec_dir .. "../../patches/2-localsend-text-input.lua"
end

describe("LocalSend text input patch", function()
    local state
    local InputText, InputDialog, MultiInputDialog
    local real_io_open, real_os_remove
    local saved_modules = {}
    local mocked = {
        "device", "ui/widget/notification", "ui/uimanager", "logger", "util",
        "libs/libkoreader-lfs", "gettext", "pluginloader", "datastorage",
        "pluginshare", "ui/widget/inputtext", "ui/widget/inputdialog",
    }

    local function mockModules()
        package.loaded["device"] = {
            input = {
                setClipboardText = function(text) state.clipboard = text end,
            },
        }
        package.loaded["ui/widget/notification"] = {
            new = function(_, o) return o end,
        }
        package.loaded["ui/uimanager"] = {
            scheduleIn = function(_, _, fn) table.insert(state.tasks, fn) end,
            unschedule = function(_, fn)
                for i = #state.tasks, 1, -1 do
                    if state.tasks[i] == fn then table.remove(state.tasks, i) end
                end
            end,
            show = function(_, widget) table.insert(state.notifications, widget.text) end,
            setDirty = function() end,
        }
        local noop = function() end
        package.loaded["logger"] = { dbg = noop, info = noop, warn = noop, err = noop }
        package.loaded["util"] = {
            pathExists = function() return true end,
            makePath = noop,
            shell_escape = function(args) return table.concat(args, " ") end,
        }
        package.loaded["libs/libkoreader-lfs"] = {
            dir = function()
                local names = {}
                for path in pairs(state.files) do
                    table.insert(names, path:match("[^/]+$"))
                end
                local i = 0
                return function()
                    i = i + 1
                    return names[i]
                end
            end,
            attributes = function(path)
                local file = state.files[path]
                return file and file.modified
            end,
        }
        package.loaded["gettext"] = function(s) return s end
        package.loaded["pluginloader"] = {
            getPluginInstance = function() return state.plugin end,
        }
        package.loaded["datastorage"] = { getFullDataDir = function() return "/ko" end }
        package.loaded["pluginshare"] = {}

        -- Minimal InputText, InputDialog and MultiInputDialog with KOReader's
        -- focus behavior: a multi-field dialog builds one InputText per field
        -- and keeps the focused one in _input_widget.
        InputText = {}
        InputText.__index = InputText
        function InputText:new(o)
            o = setmetatable(o or {}, self)
            o:init()
            return o
        end
        function InputText:init()
            self.text = self.text or ""
        end
        function InputText:getText() return self.text end
        function InputText:setText(text) self.text = text end
        function InputText:onCloseWidget() end

        InputDialog = {}
        InputDialog.__index = InputDialog
        function InputDialog:new(o)
            o = setmetatable(o or {}, self)
            o:init()
            return o
        end
        function InputDialog:init()
            self._input_widget = InputText:new{ text = self.input, parent = self }
        end
        function InputDialog:onClose() end

        package.loaded["ui/widget/inputtext"] = InputText
        package.loaded["ui/widget/inputdialog"] = InputDialog

        MultiInputDialog = setmetatable({}, { __index = InputDialog })
        MultiInputDialog.__index = MultiInputDialog
        function MultiInputDialog:init()
            InputDialog.init(self)
            self._input_widget:onCloseWidget()
            self.focused_field_idx = self.focused_field_idx or 1
            self.input_fields = {}
            for i, field in ipairs(self.fields) do
                table.insert(self.input_fields, InputText:new{
                    text = field.text,
                    idx = i,
                    focused = i == self.focused_field_idx,
                    parent = self,
                })
            end
            self._input_widget = self.input_fields[self.focused_field_idx]
        end
        function MultiInputDialog:onSwitchFocus(inputbox)
            self._input_widget = inputbox
            self.focused_field_idx = inputbox.idx
        end
        -- UIManager:close sends CloseWidget to children before the dialog's own handler.
        function MultiInputDialog:close()
            for _, field in ipairs(self.input_fields) do
                field:onCloseWidget()
            end
            self:onClose()
        end
        function MultiInputDialog:texts()
            local texts = {}
            for _, field in ipairs(self.input_fields) do
                table.insert(texts, field:getText())
            end
            return texts
        end
    end

    -- Run every task due now; tasks scheduled while running wait for the next call.
    local function runTasks()
        local due = state.tasks
        state.tasks = {}
        for _, fn in ipairs(due) do fn() end
    end

    -- Let the receiver start: open delay, startup check, first poll scheduled.
    local function startReceiver()
        runTasks()
        runTasks()
        assert.is_true(state.plugin.running)
    end

    local function receive(text)
        state.clock = state.clock + 1
        state.files[SAVE_DIR .. "/" .. state.clock .. ".txt"] = {
            content = text,
            modified = state.clock,
        }
        runTasks()
    end

    before_each(function()
        state = {
            tasks = {},
            notifications = {},
            files = {},
            clock = 0,
        }
        state.plugin = {
            running = false,
            start = function(self) self.running = true end,
            isRunning = function(self) return self.running end,
            stopServer = function(self)
                self.running = false
                state.stopped = true
            end,
        }

        for _, name in ipairs(mocked) do
            saved_modules[name] = package.loaded[name]
        end
        mockModules()

        real_io_open, real_os_remove = io.open, os.remove
        io.open = function(path, mode)
            local file = state.files[path]
            if path:sub(1, #SAVE_DIR + 1) == SAVE_DIR .. "/" then
                if not file then return nil end
                return {
                    read = function() return file.content end,
                    close = function() end,
                }
            end
            return real_io_open(path, mode)
        end
        os.remove = function(path)
            if path:sub(1, #SAVE_DIR + 1) == SAVE_DIR .. "/" then
                state.files[path] = nil
                return true
            end
            return real_os_remove(path)
        end

        dofile(patchPath())
    end)

    after_each(function()
        io.open, os.remove = real_io_open, real_os_remove
        for _, name in ipairs(mocked) do
            package.loaded[name] = saved_modules[name]
        end
    end)

    describe("multi-field dialog", function()
        it("inserts into the field with focus as focus moves 1, 2, 3 and back to 1", function()
            local dialog = MultiInputDialog:new{ fields = { {}, {}, {} } }
            startReceiver()

            for _, idx in ipairs({ 1, 2, 3, 1 }) do
                if idx ~= dialog.focused_field_idx then
                    dialog:onSwitchFocus(dialog.input_fields[idx])
                end
                receive(tostring(idx))
            end

            assert.are.same({ "11", "2", "3" }, dialog:texts())
        end)

        it("inserts into the initially focused field when it is not the first", function()
            local dialog = MultiInputDialog:new{ fields = { {}, {}, {} }, focused_field_idx = 2 }
            startReceiver()

            receive("x")

            assert.are.same({ "", "x", "" }, dialog:texts())
        end)

        it("appends to the focused field's existing text", function()
            local dialog = MultiInputDialog:new{ fields = { { text = "a" }, { text = "b" } } }
            startReceiver()

            dialog:onSwitchFocus(dialog.input_fields[2])
            receive("  c  ")

            assert.are.same({ "a", "bc" }, dialog:texts())
        end)

        it("stops the receiver when the dialog closes", function()
            local dialog = MultiInputDialog:new{ fields = { {}, {} } }
            startReceiver()

            dialog:close()

            assert.is_true(state.stopped)
            assert.are.same({}, state.tasks)
        end)
    end)

    describe("single-field input", function()
        it("inserts into an InputDialog's field", function()
            local dialog = InputDialog:new{ input = "a" }
            startReceiver()

            receive("b")

            assert.are.equal("ab", dialog._input_widget:getText())
        end)

        it("inserts into a standalone InputText", function()
            local input = InputText:new{ text = "a" }
            startReceiver()

            receive("b")

            assert.are.equal("ab", input:getText())
        end)

        it("copies text to the clipboard when the widget cannot take text", function()
            local input = InputText:new{}
            startReceiver()
            input.setText = nil
            input.getText = nil
            setmetatable(input, nil)

            receive("b")

            assert.are.equal("b", state.clipboard)
            assert.are.equal("Text copied to clipboard from LocalSend", state.notifications[#state.notifications])
        end)
    end)
end)

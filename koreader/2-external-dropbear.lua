local userpatch = require("userpatch")

userpatch.registerPatchPluginFunc("SSH", function(SSH)
    local orig_start = SSH.start
    function SSH:start(...)
        local orig_exec = os.execute
        os.execute = function(cmd)
            if type(cmd) == "string" then
                cmd = cmd:gsub("^%./dropbear", "/mnt/us/home/.local/bin/dropbear")
            end
            return orig_exec(cmd)
        end
        local ok, res = pcall(orig_start, self, ...)
        os.execute = orig_exec
        if not ok then error(res) end
        return res
    end
end)

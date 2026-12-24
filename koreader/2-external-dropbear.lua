local userpatch = require("userpatch")

userpatch.registerPatchPluginFunc("SSH", function(SSH)
    local orig_start = SSH.start
    function SSH:start(...)
        local orig_exec = os.execute
        os.execute = function(cmd)
            if type(cmd) == "string" then
                cmd = cmd:gsub("^%./dropbear([%s'\";&|])", "/mnt/us/home/.local/bin/dropbear%1")
                cmd = cmd:gsub("^%./dropbear$", "/mnt/us/home/.local/bin/dropbear")
                cmd = cmd:gsub("([%s;&|])%./dropbear([%s'\";&|])", "%1/mnt/us/home/.local/bin/dropbear%2")
                cmd = cmd:gsub("([%s;&|])%./dropbear$", "%1/mnt/us/home/.local/bin/dropbear")
            end
            return orig_exec(cmd)
        end
        local function restore(ok, ...)
            os.execute = orig_exec
            if not ok then error((...), 2) end
            return ...
        end
        return restore(pcall(orig_start, self, ...))
    end
end)

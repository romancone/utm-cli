-- Direct automation of stock UTM through its AppleScript interface. One verb per call:
--   osascript utm.applescript <verb> [arguments]
-- Every verb names a virtual machine by the identifier UTM gave it.
-- Reference: https://docs.getutm.app/scripting/scripting/

on vmById(vmId)
  tell application "UTM" to return virtual machine id vmId
end vmById

on fileRef(p)
  return POSIX file p
end fileRef

on run argv
  set verb to item 1 of argv
  tell application "UTM"
    with timeout of 1800 seconds
      if verb is "version" then
        return UTM version

      else if verb is "list" then
        set out to ""
        repeat with vm in virtual machines
          set out to out & (id of vm) & tab & (name of vm) & tab & ((status of vm) as text) & linefeed
        end repeat
        return out

      else if verb is "create" then
        -- create <name> <architecture> <memory MiB> <cores> <display> <disk> <seed> <host port>
        -- QEMU backend with hypervisor and UEFI, two VirtIO drives (disk, seed), emulated network
        -- with one loopback SSH forward.
        set vm to make new virtual machine with properties {backend:qemu, configuration:{name:(item 2 of argv), architecture:(item 3 of argv), memory:((item 4 of argv) as integer), cpu cores:((item 5 of argv) as integer), hypervisor:true, uefi:true, drives:{{interface:VirtIO, source:(my fileRef(item 7 of argv))}, {interface:VirtIO, source:(my fileRef(item 8 of argv))}}, network interfaces:{{mode:emulated, port forwards:{{protocol:TCP, host address:"127.0.0.1", host port:((item 9 of argv) as integer), guest port:22}}}}, displays:{{hardware:(item 6 of argv)}}}}
        return id of vm

      else if verb is "status" then
        return (status of my vmById(item 2 of argv)) as text

      else if verb is "start" then
        start my vmById(item 2 of argv)

      else if verb is "stop" then
        -- stop <id> request|force|kill
        set how to item 3 of argv
        if how is "request" then
          stop my vmById(item 2 of argv) by request
        else if how is "kill" then
          stop my vmById(item 2 of argv) by kill
        else
          stop my vmById(item 2 of argv) by force
        end if

      else if verb is "strip" then
        -- strip <id> <name>: keep the first drive only, drop the port forwards, set the final name.
        set vm to my vmById(item 2 of argv)
        set cfg to configuration of vm
        set name of cfg to item 3 of argv
        set drives of cfg to {item 1 of (drives of cfg)}
        set nic to item 1 of (network interfaces of cfg)
        set port forwards of nic to {}
        set network interfaces of cfg to {nic}
        update configuration of vm with cfg

      else if verb is "personalize" then
        -- personalize <id> <name> <mac address> <host port> <seed>
        -- What an operator does in UTM's settings for a new copy: a name, a new network address,
        -- a loopback SSH forward and a first-boot seed disk.
        set vm to my vmById(item 2 of argv)
        set cfg to configuration of vm
        set name of cfg to item 3 of argv
        set nic to item 1 of (network interfaces of cfg)
        set address of nic to item 4 of argv
        set port forwards of nic to {{protocol:TCP, host address:"127.0.0.1", host port:((item 5 of argv) as integer), guest port:22}}
        set network interfaces of cfg to {nic}
        set drives of cfg to {item 1 of (drives of cfg), {interface:VirtIO, source:(my fileRef(item 6 of argv))}}
        update configuration of vm with cfg

      else if verb is "describe" then
        set vm to my vmById(item 2 of argv)
        set cfg to configuration of vm
        set nic to item 1 of (network interfaces of cfg)
        set fwd to port forwards of nic
        set drv to drives of cfg
        set out to "name=" & (name of cfg) & linefeed & "architecture=" & (architecture of cfg) & linefeed & "memory_mib=" & (memory of cfg) & linefeed & "cpu_cores=" & (cpu cores of cfg) & linefeed & "uefi=" & (uefi of cfg) & linefeed & "hypervisor=" & (hypervisor of cfg) & linefeed & "display=" & (hardware of item 1 of (displays of cfg)) & linefeed & "network_mode=" & ((mode of nic) as text) & linefeed & "mac_address=" & (address of nic) & linefeed & "port_forwards=" & (count of fwd) & linefeed & "drives=" & (count of drv) & linefeed
        return out

      else if verb is "import" then
        set vm to import new virtual machine from (my fileRef(item 2 of argv))
        return id of vm

      else if verb is "export" then
        export my vmById(item 2 of argv) to (my fileRef(item 3 of argv))

      else if verb is "exec" then
        -- exec <id> <timeout seconds> <executable> [arguments...]
        -- Runs a program in the guest through the QEMU guest agent, waits for it and returns
        -- "exit=<code>" on the first line, then its standard output and standard error.
        set vm to my vmById(item 2 of argv)
        set limit to (item 3 of argv) as integer
        set args to {}
        if (count of argv) > 4 then set args to items 5 thru -1 of argv
        set p to execute of vm at (item 4 of argv) with arguments args with output capturing
        set t0 to current date
        repeat
          set r to get result of p
          if exited of r then exit repeat
          if ((current date) - t0) > limit then error "the guest program did not finish within " & limit & " seconds"
          delay 1
        end repeat
        set code to "none"
        try
          set code to (exit code of r) as text
        end try
        set outText to ""
        try
          set outText to output text of r
        end try
        set errText to ""
        try
          set errText to error text of r
        end try
        return "exit=" & code & linefeed & outText & errText

      else if verb is "clone" then
        -- clone <id>: UTM's own Clone (the duplicate command) of a stopped VM. The caller finds the new
        -- VM's identifier by comparing the list before and after.
        duplicate my vmById(item 2 of argv)

      else if verb is "macs" then
        -- macs <id>: the MAC address of every network adapter, one per line, in adapter order.
        set cfg to configuration of my vmById(item 2 of argv)
        set nics to network interfaces of cfg
        set out to ""
        repeat with k from 1 to (count of nics)
          set out to out & (address of (item k of nics)) & linefeed
        end repeat
        return out

      else if verb is "set-mac" then
        -- set-mac <id> <adapter number, from 1> <mac address>: what Random next to the MAC address does in
        -- UTM's network settings, with the address given.
        set vm to my vmById(item 2 of argv)
        set cfg to configuration of vm
        set nics to network interfaces of cfg
        set nic to item ((item 3 of argv) as integer) of nics
        set address of nic to item 4 of argv
        set item ((item 3 of argv) as integer) of nics to nic
        set network interfaces of cfg to nics
        update configuration of vm with cfg

      else if verb is "delete" then
        delete my vmById(item 2 of argv)

      else
        error "unknown verb: " & verb
      end if
    end timeout
  end tell
end run

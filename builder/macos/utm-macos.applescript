-- The verbs of stock UTM that exist only for macOS guests (UTM 5 on macOS 27). They are kept out of
-- shared/utm.applescript so that script still compiles against a UTM without them.
-- File references are made outside the UTM tell block, so the script resolves them, not UTM.
on fileRef(p)
  return POSIX file p
end fileRef

on readSecret(p)
  return read (POSIX file p) as «class utf8»
end readSecret

on run argv
  set verb to item 1 of argv
  tell application "UTM"
    with timeout of 1800 seconds
      if verb is "restore" then
        set ipsw to my fileRef(item 3 of argv)
        set vm to make new virtual machine with properties {backend:apple, configuration:{name:(item 2 of argv), os:macOS, macRecoveryIpsw:ipsw, memory:((item 4 of argv) as integer), cpu cores:((item 5 of argv) as integer), drives:{{guest size:((item 6 of argv) as integer)}}}}
        install vm
        return id of vm
      end if
      if verb is "minimize" then
        -- The VM keeps its display (and so its GPU); only its window on the Mac is put in the Dock.
        set miniaturized of window (item 2 of argv) to true
        return miniaturized of window (item 2 of argv)
      end if
      set vm to virtual machine id (item 2 of argv)
      if verb is "drop-seed" then
        -- Keep the system disk only: the seed volume of a copy is removed after its first boot.
        set cfg to configuration of vm
        set drives of cfg to {item 1 of (drives of cfg)}
        update configuration of vm with cfg
        set cfg to configuration of vm
        set remaining to drives of cfg
        return count of remaining
      end if
      if verb is "progress" then
        set resultRecord to query install vm
        return (installing of resultRecord as text) & tab & (progress of resultRecord as text)
      else if verb is "provision" then
        -- The throwaway password travels by file, so it is absent from process arguments.
        set buildPassword to my readSecret(item 3 of argv)
        -- The console account itself, with automatic login; provisioning skips Setup Assistant.
        start vm provisioning {username:"vmuser", full name:"UTM guest", password:buildPassword, automatic login:true, remote login:true}
      else if verb is "ip" then
        set AppleScript's text item delimiters to linefeed
        return (query ip vm) as text
      end if
    end timeout
  end tell
end run

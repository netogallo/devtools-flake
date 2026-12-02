/**
The polkit rule that lets members of the 'wheel' group power the
sandbox off without authenticating. This is shared by every sandbox
virtualisation mode (the 'systemd-nspawn' container and the 'qemu'
virtual machine, see 'sandbox/setup-nspawn.nix' and
'sandbox/setup-qemu.nix') so the rule lives in a single place instead
of being duplicated across the setup modules.

Both setup modules hardcode the sandbox user as a member of 'wheel'
(see their 'users.users.<user-name>.extraGroups'), so authorizing
'wheel' is equivalent to authorizing the sandbox user.
*/
{ ... }:
{
  security.polkit = {
    enable = true;
    extraConfig = ''
      polkit.addRule(function(action, subject) {
        if (subject.isInGroup("wheel") &&
            (action.id == "org.freedesktop.login1.power-off" ||
             action.id == "org.freedesktop.login1.power-off-multiple-sessions" ||
             action.id == "org.freedesktop.login1.power-off-ignore-inhibit")) {
          return polkit.Result.YES;
        }
      });
    '';
  };
}

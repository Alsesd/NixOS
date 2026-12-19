_: {
  flake.nixosModules.host-vps-emr-hardware = {modulesPath, ...}: {
    imports = [
      (modulesPath + "/profiles/qemu-guest.nix")
    ];

    boot = {
      initrd.availableKernelModules = ["virtio_pci" "virtio_scsi" "virtio_blk" "ahci" "sd_mod" "sr_mod"];

      # Contabo VPS boot via SeaBIOS; EFI support + removable install keeps it bootable if that ever changes.
      # Disko fills boot.loader.grub.devices from the EF02 partition.
      loader.grub = {
        enable = true;
        efiSupport = true;
        efiInstallAsRemovable = true;
      };
    };

    services.qemuGuest.enable = true;

    zramSwap = {
      enable = true;
      algorithm = "zstd";
      memoryPercent = 50;
    };

    nixpkgs.hostPlatform = "x86_64-linux";
  };
}

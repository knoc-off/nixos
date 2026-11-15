# Single source of truth for every Zigbee device: which room it's in, what
# kind of thing it is, and its IEEE address. Everything else -- zigbee2mqtt's
# friendly name, HA's suggested area, which bulbs the lighting service drives
# and its zigbee groups, the dashboard -- is derived from this one table.
# Rename or move a device by editing its entry here; every consumer follows
# in one rebuild.
#
# Room is structural, not an annotation: a device only exists inside
# `rawDevices.<room>.<device>`, so it is physically impossible for a device's
# key and its room to disagree (unlike a flat list with a separate `room =`
# field, which can silently point at the wrong room). Nix's own duplicate-key
# check means two devices can never collide on `<room>.<key>` either --
# defining the same attribute twice is a hard eval error, not silent
# overwrite, so no separate uniqueness check is needed.
#
# `kind` drives dashboard presentation defaults (icon, card type) -- see
# services/home-assistant/dashboard.nix. It carries no z2m/HA semantics of
# its own. It's a plain string-valued attrset (not an enum type) purely so a
# typo like `kinds.ligth` fails at eval time instead of silently producing a
# `kind` that matches no case downstream.
#
# Renaming or moving a device here also renames its HA entity_ids: the
# ha-entity-rename oneshot reconciles them against this table on every start
# (see services/ha-entity-rename.nix), matching on unique_id so the IEEE
# address -- not the old name -- is what anchors the identity. Recorder
# migrates the history along with it.
#
# The `id` below is therefore the only value that must never change. Edit a
# device's key freely; edit its `id` and HA will treat it as a new device.
let
  kinds = {
    light = "light";
    plug = "plug";
    button = "button";
    motion = "motion";
    sensor = "sensor";
    # Mains-powered presence (mmWave): kept apart from `motion` so the
    # dashboard's battery card doesn't expect a battery entity for it.
    presence = "presence";
    door = "door";
  };

  # Display label plus the friendly-name prefix each device in the room gets
  # (hyphen-free -- z2m friendly names double as MQTT topic segments).
  roomMeta = {
    living-room = {
      label = "Living Room";
      slug = "livingroom";
    };
    kitchen = {
      label = "Kitchen";
      slug = "kitchen";
    };
    bedroom = {
      label = "Bedroom";
      slug = "bedroom";
    };
    bathroom = {
      label = "Bathroom";
      slug = "bathroom";
    };
    hallway = {
      label = "Hallway";
      slug = "hallway";
    };
    cupboard = {
      label = "Cupboard";
      slug = "cupboard";
    };
    # Holding pen for freshly paired devices until they get a real room.
    unassigned = {
      label = "Unassigned";
      slug = "unassigned";
    };
  };

  # `id`: zigbee IEEE address (the permanent, hardware-anchored identifier).
  rawDevices = {
    living-room = {
      light = {
        id = "0x001788010ffdd431";
        kind = kinds.light;
      };
      carla_desk_lamp = {
        id = "0xa4c13861447acbe2";
        kind = kinds.plug;
      };
      standing_lamp = {
        id = "0xa4c1388762b9e41c";
        kind = kinds.plug;
      };
      button = {
        id = "0xa4c1381618f0f10c";
        kind = kinds.button;
      };
      presence = {
        # SONOFF SNZB-06P, mmWave presence (mains-powered).
        id = "0xa4c1381adbb5ffff";
        kind = kinds.presence;
      };
      motion = {
        # SONOFF SNZB-03P, PIR.
        id = "0x8c73dafffe2a5db4";
        kind = kinds.motion;
      };
      # innr RB 272 T, E27 tunable white.
      bulb_1 = {
        id = "0xa4c138b3cc6dde4f";
        kind = kinds.light;
      };
      bulb_2 = {
        id = "0xa4c138b5a0df5077";
        kind = kinds.light;
      };
    };

    kitchen = {
      light = {
        id = "0x001788010f2c1a11";
        kind = kinds.light;
      };
      plug = {
        id = "0xa4c1388806d132cb";
        kind = kinds.plug;
      };
      motion = {
        # SONOFF SNZB-03P, PIR.
        id = "0x8c73dafffe69f863";
        kind = kinds.motion;
      };
      temp_probe = {
        # SONOFF SNZB-02LD, waterproof probe.
        id = "0xa4c1380900f2ffff";
        kind = kinds.sensor;
      };
    };

    bedroom = {
      button = {
        id = "0xa4c138aa5aaccfa5";
        kind = kinds.button;
      };
      dial = {
        # Tuya TS004F, 4-button scene dial.
        id = "0xa4c13880fa2af7d7";
        kind = kinds.button;
      };
      # innr RB 272 T, E27 tunable white.
      bulb_1 = {
        id = "0xa4c13853eafa4f03";
        kind = kinds.light;
      };
      bulb_2 = {
        id = "0xa4c1382ff48143c3";
        kind = kinds.light;
      };
      presence = {
        # SONOFF SNZB-06P, mmWave presence (mains-powered).
        id = "0xa4c1381adca2ffff";
        kind = kinds.presence;
      };
    };

    # Sensor placement below is provisional -- move each entry once the
    # device is physically mounted.
    bathroom = {
      # innr RB 272 T, E27 tunable white.
      bulb_1 = {
        id = "0xa4c1381c62a4dcd6";
        kind = kinds.light;
      };
      bulb_2 = {
        id = "0xa4c138d29d027109";
        kind = kinds.light;
      };
      bulb_3 = {
        # innr RS 242 C, GU10 colour spot.
        id = "0xa4c138065c3b540a";
        kind = kinds.light;
      };
      door = {
        # SONOFF SNZB-04P, door/window contact.
        id = "0x449fdafffe22821e";
        kind = kinds.door;
      };
      presence = {
        # SONOFF SNZB-06P, mmWave presence (mains-powered).
        id = "0xa4c1381ad1beffff";
        kind = kinds.presence;
      };
      # Tuya TS011F plug, left on: no room script drives it (see `notLamps`).
      plug = {
        id = "0xa4c1385aef501143";
        kind = kinds.plug;
      };
    };

    hallway = {
      # innr RB 272 T, E27 tunable white.
      bulb_1 = {
        id = "0xa4c138375abc6157";
        kind = kinds.light;
      };
      bulb_2 = {
        id = "0xa4c1389ddc727680";
        kind = kinds.light;
      };
      motion = {
        # SONOFF SNZB-03P, PIR.
        id = "0x8c73dafffe2a469b";
        kind = kinds.motion;
      };
    };

    # Hue bulbs sit alone (kitchen, cupboard) and the innr ones together: the
    # brands render the same colour temperature differently.
    cupboard = {
      # Philips Hue.
      bulb = {
        id = "0x001788010f2c225a";
        kind = kinds.light;
      };
      door = {
        # SONOFF SNZB-04P, door/window contact.
        id = "0x449fdafffe3414d6";
        kind = kinds.door;
      };
    };

    unassigned = {
      # Tuya ZG-204ZM, presence + motion size; drives the cat doorbell.
      cat_motion = {
        id = "0xa4c138ce243fe709";
        kind = kinds.motion;
      };
    };
  };
in
rec {
  inherit kinds;
  rooms = builtins.mapAttrs (roomKey: meta: meta // { name = roomKey; }) roomMeta;

  # Dashboard order: these first, the rest alphabetically after.
  pinnedRooms = [ "living-room" "bedroom" ];
  roomOrder = pinnedRooms ++ builtins.filter (r: !builtins.elem r pinnedRooms) (builtins.attrNames roomMeta);

  # Zigbee groups. `id` is the Zigbee group ID (1-65534, must be stable --
  # changing it orphans the group on every member device's radio).
  #
  # One group per lit room, holding the bulbs the lighting service drives
  # there (see `lit` below), so a room-wide change can go out as a single
  # command and the bulbs switch together.
  #
  # Plugs stay out: a plug ignores a group brightness command, but z2m then
  # reports every member ON, so HA and the lighting service saw the plug on
  # while it was off.
  #
  # Only `friendly_name` reaches configuration.yaml: z2m removed
  # `groups.<id>.devices` in settings version 2 and silently drops it, so
  # membership is applied at runtime by the z2m-groups oneshot (see
  # services/z2m-groups.nix) via the bridge request API.
  #
  # A `bind = { from = <device>; clusters = [...]; }` here additionally binds a
  # button's endpoint straight to the group at the Zigbee level, so it keeps
  # controlling the group with this host powered off. Left off for now -- the
  # button is battery-powered and must be awake to accept the bind, so it
  # needs a manual press at the moment z2m-groups runs. Re-add when wanted.
  groupIds = {
    living-room = 1;
    bathroom = 2;
    hallway = 3;
    bedroom = 4;
  };
  zigbeeGroups = builtins.listToAttrs (
    map (roomKey: {
      name = builtins.replaceStrings [ "-" ] [ "_" ] roomKey;
      value = {
        id = groupIds.${roomKey};
        room = roomKey;
        members = builtins.filter (d: d.kind == kinds.light) (builtins.attrValues lit.${roomKey});
      };
    }) (builtins.attrNames groupIds)
  );

  # Lights and plugs the lighting service owns, per room. Everything of
  # those kinds, except plugs that power something other than a lamp and
  # the unassigned holding pen (no room script drives it).
  notLamps = [
    devices.kitchen.plug
    devices.bathroom.plug
  ];
  lit = builtins.mapAttrs (
    _: ds:
    filterAttrs (
      _: d: (d.kind == kinds.light || d.kind == kinds.plug) && !(builtins.elem d notLamps)
    ) ds
  ) (builtins.removeAttrs devices [ "unassigned" ]);
  filterAttrs =
    pred: set:
    builtins.listToAttrs (
      builtins.filter (kv: pred kv.name kv.value) (
        map (name: {
          inherit name;
          value = set.${name};
        }) (builtins.attrNames set)
      )
    );

  # `rawDevices` with each entry's zigbee2mqtt friendly name (`<slug>_<key>`)
  # and resolved room record filled in, so a consumer holding just the device
  # value (e.g. after `attrValues`) still knows its own topic name and room
  # without re-deriving either from the nesting it came from.
  devices = builtins.mapAttrs (
    roomKey: devs:
    let
      room = rooms.${roomKey};
    in
    builtins.mapAttrs (devKey: d: d // {
      name = "${room.slug}_${devKey}";
      inherit room;
    }) devs
  ) rawDevices;

  # Flat list of every device value, for consumers that just need to iterate
  # all of them (e.g. generating z2m's IEEE -> friendly_name map) and don't
  # care about the room/device-key nesting.
  allDevices = builtins.concatLists (map builtins.attrValues (builtins.attrValues devices));
}

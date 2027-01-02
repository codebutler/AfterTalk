// ServiceContractAnswers.swift
// AfterTalkDaemonTests
//
// What each service answers in `ServiceContractTests`: one line for each field, `*` for what
// differs from run to run. After a wanted change, run the tests with
// `AFTERTALK_WRITE_CONTRACT=<folder>` and copy the lines that they write there.

let serviceContractAnswers: [String: String] = [
    "afp_server": #"""
        # start
        active_sessions = []
        config.allow_change_password = true
        config.allow_guest = true
        config.appletalk_uams[0] = "No User Authent"
        config.appletalk_uams[1] = "Cleartxt Passwrd"
        config.appletalk_uams[2] = "Randnum Exchange"
        config.appletalk_uams[3] = "2-Way Randnum exchange"
        config.appletalk_uams[4] = "DHCAST128"
        config.appletalk_uams[5] = "DHX2"
        config.auth_user = "owner"
        config.enable_appletalk = false
        config.enable_tcp = true
        config.login_message = ""
        config.mac_encoding = "macroman"
        config.proxy_volumes[0].display_name = "Remote"
        config.proxy_volumes[0].host = "127.0.0.1"
        config.proxy_volumes[0].is_guest = false
        config.proxy_volumes[0].port = 9
        config.proxy_volumes[0].read_only = false
        config.proxy_volumes[0].url = "afp://ann@127.0.0.1:9/Far"
        config.proxy_volumes[0].username = "ann"
        config.proxy_volumes[0].volume = "Far"
        config.proxy_volumes[0].volume_id = 3
        config.server_name = "Files"
        config.supports_change_password = true
        config.tcp_host = "127.0.0.1"
        config.tcp_port = *
        config.tcp_uams[0] = "No User Authent"
        config.tcp_uams[1] = "Randnum Exchange"
        config.tcp_uams[2] = "2-Way Randnum exchange"
        config.tcp_uams[3] = "DHCAST128"
        config.tcp_uams[4] = "DHX2"
        config.uam_policy_uniform = true
        config.unicode_normalization = "nfc"
        config.user_count = 1
        config.volumes[0] = "Work"
        config.volumes[1] = "Disk"
        config.volumes[2] = "Remote"
        kind = "afp_server"
        networks = []
        proxy_volumes[0].display_name = "Remote"
        proxy_volumes[0].host = "127.0.0.1"
        proxy_volumes[0].is_guest = false
        proxy_volumes[0].port = 9
        proxy_volumes[0].read_only = false
        proxy_volumes[0].url = "afp://ann@127.0.0.1:9/Far"
        proxy_volumes[0].username = "ann"
        proxy_volumes[0].volume = "Far"
        proxy_volumes[0].volume_id = 3
        service_id = "it"
        volumes[0] = "Work"
        volumes[1] = "Disk"
        volumes[2] = "Remote"
        # list_volumes
        count = 3
        service_id = "it"
        volumes[0].fix_a_fork = false
        volumes[0].guest_write = true
        volumes[0].is_disk_image = false
        volumes[0].is_read_only = false
        volumes[0].is_remote_afp = false
        volumes[0].kind = "folder"
        volumes[0].legacy_volume_cap = "none"
        volumes[0].name = "Work"
        volumes[0].p2p_audience = "local_only"
        volumes[0].quota_mb = null
        volumes[0].time_machine = false
        volumes[0].volume_id = 1
        volumes[1].fix_a_fork = false
        volumes[1].guest_write = false
        volumes[1].is_disk_image = true
        volumes[1].is_read_only = true
        volumes[1].is_remote_afp = false
        volumes[1].kind = "disk_image"
        volumes[1].legacy_volume_cap = "none"
        volumes[1].name = "Disk"
        volumes[1].p2p_audience = "local_only"
        volumes[1].quota_mb = null
        volumes[1].time_machine = false
        volumes[1].volume_id = 2
        volumes[2].fix_a_fork = false
        volumes[2].guest_write = false
        volumes[2].is_disk_image = false
        volumes[2].is_read_only = false
        volumes[2].is_remote_afp = true
        volumes[2].kind = "remote_afp"
        volumes[2].legacy_volume_cap = "none"
        volumes[2].name = "Remote"
        volumes[2].p2p_audience = "local_only"
        volumes[2].quota_mb = null
        volumes[2].remote_afp.host = "127.0.0.1"
        volumes[2].remote_afp.is_guest = false
        volumes[2].remote_afp.port = 9
        volumes[2].remote_afp.url = "afp://ann@127.0.0.1:9/Far"
        volumes[2].remote_afp.username = "ann"
        volumes[2].remote_afp.volume = "Far"
        volumes[2].time_machine = false
        volumes[2].volume_id = 3
        # add_volume
        fix_a_fork = false
        is_disk_image = false
        is_read_only = false
        kind = "folder"
        legacy_volume_cap = "none"
        name = "FOLDER"
        ok = true
        p2p_audience = "local_only"
        quota_mb = 50
        service_id = "it"
        time_machine = false
        volume_id = 4
        # add_volume
        container_format = "Raw HFS"
        is_disk_image = true
        is_read_only = true
        kind = "disk_image"
        name = "Floppy"
        ok = true
        p2p_audience = "local_only"
        quota_mb = null
        service_id = "it"
        time_machine = false
        volume_id = 5
        # add_volume
        is_read_only = false
        is_remote_afp = true
        kind = "remote_afp"
        name = "Second"
        ok = true
        p2p_audience = "local_only"
        remote_afp.host = "127.0.0.1"
        remote_afp.is_guest = true
        remote_afp.port = 9
        remote_afp.url = "afp://127.0.0.1:9/Other"
        remote_afp.username = null
        remote_afp.volume = "Other"
        service_id = "it"
        volume_id = 6
        # add_volume
        error: Directory does not exist: FOLDER/missing
        # add_volume
        error: Failed to open classic disk image 'FOLDER/missing.dsk': AFPVolumeError(resultCode: -5018, message: "Disk image file does not exist: FOLDER/missing.dsk")
        # update_volume
        ok = true
        service_id = "it"
        updated = true
        volume_id = 1
        # update_volume
        ok = false
        service_id = "it"
        updated = false
        # remove_volume
        ok = true
        removed = true
        service_id = "it"
        volume_id = 5
        # list_volumes
        count = 5
        service_id = "it"
        volumes[0].fix_a_fork = false
        volumes[0].guest_write = false
        volumes[0].is_disk_image = false
        volumes[0].is_read_only = true
        volumes[0].is_remote_afp = false
        volumes[0].kind = "folder"
        volumes[0].legacy_volume_cap = "none"
        volumes[0].name = "Play"
        volumes[0].p2p_audience = "local_only"
        volumes[0].quota_mb = null
        volumes[0].time_machine = false
        volumes[0].volume_id = 1
        volumes[1].fix_a_fork = false
        volumes[1].guest_write = false
        volumes[1].is_disk_image = true
        volumes[1].is_read_only = true
        volumes[1].is_remote_afp = false
        volumes[1].kind = "disk_image"
        volumes[1].legacy_volume_cap = "none"
        volumes[1].name = "Disk"
        volumes[1].p2p_audience = "local_only"
        volumes[1].quota_mb = null
        volumes[1].time_machine = false
        volumes[1].volume_id = 2
        volumes[2].fix_a_fork = false
        volumes[2].guest_write = false
        volumes[2].is_disk_image = false
        volumes[2].is_read_only = false
        volumes[2].is_remote_afp = true
        volumes[2].kind = "remote_afp"
        volumes[2].legacy_volume_cap = "none"
        volumes[2].name = "Remote"
        volumes[2].p2p_audience = "local_only"
        volumes[2].quota_mb = null
        volumes[2].remote_afp.host = "127.0.0.1"
        volumes[2].remote_afp.is_guest = false
        volumes[2].remote_afp.port = 9
        volumes[2].remote_afp.url = "afp://ann@127.0.0.1:9/Far"
        volumes[2].remote_afp.username = "ann"
        volumes[2].remote_afp.volume = "Far"
        volumes[2].time_machine = false
        volumes[2].volume_id = 3
        volumes[3].fix_a_fork = false
        volumes[3].guest_write = false
        volumes[3].is_disk_image = false
        volumes[3].is_read_only = false
        volumes[3].is_remote_afp = false
        volumes[3].kind = "folder"
        volumes[3].legacy_volume_cap = "none"
        volumes[3].name = "FOLDER"
        volumes[3].p2p_audience = "local_only"
        volumes[3].quota_mb = 50
        volumes[3].time_machine = false
        volumes[3].volume_id = 4
        volumes[4].fix_a_fork = false
        volumes[4].guest_write = false
        volumes[4].is_disk_image = false
        volumes[4].is_read_only = false
        volumes[4].is_remote_afp = true
        volumes[4].kind = "remote_afp"
        volumes[4].legacy_volume_cap = "none"
        volumes[4].name = "Second"
        volumes[4].p2p_audience = "local_only"
        volumes[4].quota_mb = null
        volumes[4].remote_afp.host = "127.0.0.1"
        volumes[4].remote_afp.is_guest = true
        volumes[4].remote_afp.port = 9
        volumes[4].remote_afp.url = "afp://127.0.0.1:9/Other"
        volumes[4].remote_afp.username = null
        volumes[4].remote_afp.volume = "Other"
        volumes[4].time_machine = false
        volumes[4].volume_id = 6
        # broadcast_message
        broadcast = "Hello"
        ok = true
        service_id = "it"
        # broadcast_message
        error: 'message' is required.
        # disconnect_peer
        disconnected_peer = "p"
        ok = true
        service_id = "it"
        # disconnect_session
        disconnected_session_id = 7
        ok = false
        service_id = "it"
        # cancel_shutdown
        action = "cancel_shutdown"
        ok = true
        service_id = "it"
        # set_login_message
        login_message = "Welcome"
        ok = true
        service_id = "it"
        # dance
        error: Unsupported action 'dance' for service kind 'afp_server'.
        # status
        active_sessions = []
        config.allow_change_password = true
        config.allow_guest = true
        config.appletalk_uams[0] = "No User Authent"
        config.appletalk_uams[1] = "Cleartxt Passwrd"
        config.appletalk_uams[2] = "Randnum Exchange"
        config.appletalk_uams[3] = "2-Way Randnum exchange"
        config.appletalk_uams[4] = "DHCAST128"
        config.appletalk_uams[5] = "DHX2"
        config.auth_user = "owner"
        config.enable_appletalk = false
        config.enable_tcp = true
        config.login_message = ""
        config.mac_encoding = "macroman"
        config.proxy_volumes[0].display_name = "Remote"
        config.proxy_volumes[0].host = "127.0.0.1"
        config.proxy_volumes[0].is_guest = false
        config.proxy_volumes[0].port = 9
        config.proxy_volumes[0].read_only = false
        config.proxy_volumes[0].url = "afp://ann@127.0.0.1:9/Far"
        config.proxy_volumes[0].username = "ann"
        config.proxy_volumes[0].volume = "Far"
        config.proxy_volumes[0].volume_id = 3
        config.server_name = "Files"
        config.supports_change_password = true
        config.tcp_host = "127.0.0.1"
        config.tcp_port = *
        config.tcp_uams[0] = "No User Authent"
        config.tcp_uams[1] = "Randnum Exchange"
        config.tcp_uams[2] = "2-Way Randnum exchange"
        config.tcp_uams[3] = "DHCAST128"
        config.tcp_uams[4] = "DHX2"
        config.uam_policy_uniform = true
        config.unicode_normalization = "nfc"
        config.user_count = 1
        config.volumes[0] = "Work"
        config.volumes[1] = "Disk"
        config.volumes[2] = "Remote"
        kind = "afp_server"
        networks = []
        proxy_volumes[0].display_name = "Remote"
        proxy_volumes[0].host = "127.0.0.1"
        proxy_volumes[0].is_guest = false
        proxy_volumes[0].port = 9
        proxy_volumes[0].read_only = false
        proxy_volumes[0].url = "afp://ann@127.0.0.1:9/Far"
        proxy_volumes[0].username = "ann"
        proxy_volumes[0].volume = "Far"
        proxy_volumes[0].volume_id = 3
        proxy_volumes[1].display_name = "Second"
        proxy_volumes[1].host = "127.0.0.1"
        proxy_volumes[1].is_guest = true
        proxy_volumes[1].port = 9
        proxy_volumes[1].read_only = false
        proxy_volumes[1].url = "afp://127.0.0.1:9/Other"
        proxy_volumes[1].username = null
        proxy_volumes[1].volume = "Other"
        proxy_volumes[1].volume_id = 6
        service_id = "it"
        volumes[0] = "Play"
        volumes[1] = "Disk"
        volumes[2] = "Remote"
        volumes[3] = "FOLDER"
        volumes[4] = "Second"
        # stop
        kind = "afp_server"
        service_id = "it"
        stopped = true
        """#,
    "airprint_bridge": #"""
        # start
        advertised_host = *
        bind_host = "127.0.0.1"
        bonjour_enabled = false
        is_running = true
        kind = "airprint_bridge"
        networks[0].address = *
        networks[0].interface = "ETHERNET"
        port = *
        printers[0].address = *
        printers[0].appletalk_target = "Office"
        printers[0].color_supported = false
        printers[0].display_name = "Office"
        printers[0].id = "office"
        printers[0].interface = ""
        printers[0].ipp_uri = *
        printers[0].printer_type = "laserwriter"
        printers[0].uuid = *
        printers[0].zone = "*"
        recent_jobs = []
        service_id = "it"
        # list_printers
        count = 1
        printers[0].appletalk_target = "Office"
        printers[0].color_supported = false
        printers[0].display_name = "Office"
        printers[0].id = "office"
        printers[0].ipp_uri = *
        printers[0].printer_type = "laserwriter"
        service_id = "it"
        # list_jobs
        count = 0
        jobs = []
        service_id = "it"
        # dance
        error: Unsupported action 'dance' for service kind 'airprint_bridge'.
        # status
        advertised_host = *
        bind_host = "127.0.0.1"
        bonjour_enabled = false
        is_running = true
        kind = "airprint_bridge"
        networks[0].address = *
        networks[0].interface = "ETHERNET"
        port = *
        printers[0].address = *
        printers[0].appletalk_target = "Office"
        printers[0].color_supported = false
        printers[0].display_name = "Office"
        printers[0].id = "office"
        printers[0].interface = ""
        printers[0].ipp_uri = *
        printers[0].printer_type = "laserwriter"
        printers[0].uuid = *
        printers[0].zone = "*"
        recent_jobs = []
        service_id = "it"
        # stop
        kind = "airprint_bridge"
        service_id = "it"
        stopped = true
        """#,
    "arap": #"""
        # start
        active_clients = 0
        clients = []
        is_running = true
        kind = "arap"
        network = 500
        ppp_gateway_ip = "192.168.200.1"
        ppp_primary_dns = "1.1.1.1"
        ppp_secondary_dns = "8.8.8.8"
        ppp_subnet = "192.168.200.0/24"
        protocol_mode = "auto"
        serial_active = false
        serial_device = null
        service_id = "it"
        tcp_bound_address = *
        tcp_bound_port = *
        total_sessions_served = 0
        zone = "Dial-In"
        # disconnect_client
        client_id = "c"
        disconnected = false
        service_id = "it"
        # disconnect_client
        error: 'client_id' is required for ARAP disconnect_client.
        # dance
        error: Unsupported action 'dance' for service kind 'arap'.
        # status
        active_clients = 0
        clients = []
        is_running = true
        kind = "arap"
        network = 500
        ppp_gateway_ip = "192.168.200.1"
        ppp_primary_dns = "1.1.1.1"
        ppp_secondary_dns = "8.8.8.8"
        ppp_subnet = "192.168.200.0/24"
        protocol_mode = "auto"
        serial_active = false
        serial_device = null
        service_id = "it"
        tcp_bound_address = *
        tcp_bound_port = *
        total_sessions_served = 0
        zone = "Dial-In"
        # stop
        kind = "arap"
        service_id = "it"
        stopped = true
        """#,
    "backup": #"""
        # start
        is_scheduler_running = false
        jobs[0].health = "neverBackedUp"
        jobs[0].isRunning = false
        jobs[0].job.createdAt = *
        jobs[0].job.destinationPath = "FOLDER/backup"
        jobs[0].job.enabled = true
        jobs[0].job.id = "first"
        jobs[0].job.includeSystemFolders = false
        jobs[0].job.interval = "daily"
        jobs[0].job.isGuest = false
        jobs[0].job.name = "Backup"
        jobs[0].job.remoteSubpath = "/"
        jobs[0].job.transport.host = "127.0.0.1"
        jobs[0].job.transport.port = 9
        jobs[0].job.transport.transportType = "tcp"
        jobs[0].job.username = "ann"
        jobs[0].job.volumeName = "V"
        jobs[0].nextScheduledAt = *
        jobs[0].snapshotCount = 0
        kind = "backup"
        overdue_count = 0
        running_count = 0
        service_id = "it"
        # add_job
        job.createdAt = *
        job.destinationPath = "FOLDER/backup"
        job.enabled = true
        job.id = "second"
        job.includeSystemFolders = false
        job.interval = "daily"
        job.isGuest = false
        job.name = "Backup"
        job.remoteSubpath = "/"
        job.transport.host = "127.0.0.1"
        job.transport.port = 9
        job.transport.transportType = "tcp"
        job.username = "ann"
        job.volumeName = "V"
        ok = true
        service_id = "it"
        # list_jobs
        is_scheduler_running = false
        jobs[0].health = "neverBackedUp"
        jobs[0].isRunning = false
        jobs[0].job.createdAt = *
        jobs[0].job.destinationPath = "FOLDER/backup"
        jobs[0].job.enabled = true
        jobs[0].job.id = "first"
        jobs[0].job.includeSystemFolders = false
        jobs[0].job.interval = "daily"
        jobs[0].job.isGuest = false
        jobs[0].job.name = "Backup"
        jobs[0].job.remoteSubpath = "/"
        jobs[0].job.transport.host = "127.0.0.1"
        jobs[0].job.transport.port = 9
        jobs[0].job.transport.transportType = "tcp"
        jobs[0].job.username = "ann"
        jobs[0].job.volumeName = "V"
        jobs[0].nextScheduledAt = *
        jobs[0].snapshotCount = 0
        jobs[1].health = "neverBackedUp"
        jobs[1].isRunning = false
        jobs[1].job.createdAt = *
        jobs[1].job.destinationPath = "FOLDER/backup"
        jobs[1].job.enabled = true
        jobs[1].job.id = "second"
        jobs[1].job.includeSystemFolders = false
        jobs[1].job.interval = "daily"
        jobs[1].job.isGuest = false
        jobs[1].job.name = "Backup"
        jobs[1].job.remoteSubpath = "/"
        jobs[1].job.transport.host = "127.0.0.1"
        jobs[1].job.transport.port = 9
        jobs[1].job.transport.transportType = "tcp"
        jobs[1].job.username = "ann"
        jobs[1].job.volumeName = "V"
        jobs[1].nextScheduledAt = *
        jobs[1].snapshotCount = 0
        overdue_count = 0
        running_count = 0
        service_id = "it"
        # cancel
        error: No backup for 'Backup' is running.
        # list_snapshots
        count = 0
        job_id = "first"
        service_id = "it"
        snapshots = []
        # list_snapshots
        count = 0
        destination = "FOLDER/none"
        service_id = "it"
        snapshots = []
        # remove_job
        job_id = "second"
        ok = true
        removed = true
        service_id = "it"
        # run_now
        error: 'job_id' is required for run_now.
        # refresh
        is_scheduler_running = false
        jobs[0].health = "neverBackedUp"
        jobs[0].isRunning = false
        jobs[0].job.createdAt = *
        jobs[0].job.destinationPath = "FOLDER/backup"
        jobs[0].job.enabled = true
        jobs[0].job.id = "first"
        jobs[0].job.includeSystemFolders = false
        jobs[0].job.interval = "daily"
        jobs[0].job.isGuest = false
        jobs[0].job.name = "Backup"
        jobs[0].job.remoteSubpath = "/"
        jobs[0].job.transport.host = "127.0.0.1"
        jobs[0].job.transport.port = 9
        jobs[0].job.transport.transportType = "tcp"
        jobs[0].job.username = "ann"
        jobs[0].job.volumeName = "V"
        jobs[0].nextScheduledAt = *
        jobs[0].snapshotCount = 0
        kind = "backup"
        overdue_count = 0
        running_count = 0
        service_id = "it"
        # dance
        error: Unsupported action 'dance' for service kind 'backup'.
        # status
        is_scheduler_running = false
        jobs[0].health = "neverBackedUp"
        jobs[0].isRunning = false
        jobs[0].job.createdAt = *
        jobs[0].job.destinationPath = "FOLDER/backup"
        jobs[0].job.enabled = true
        jobs[0].job.id = "first"
        jobs[0].job.includeSystemFolders = false
        jobs[0].job.interval = "daily"
        jobs[0].job.isGuest = false
        jobs[0].job.name = "Backup"
        jobs[0].job.remoteSubpath = "/"
        jobs[0].job.transport.host = "127.0.0.1"
        jobs[0].job.transport.port = 9
        jobs[0].job.transport.transportType = "tcp"
        jobs[0].job.username = "ann"
        jobs[0].job.volumeName = "V"
        jobs[0].nextScheduledAt = *
        jobs[0].snapshotCount = 0
        kind = "backup"
        overdue_count = 0
        running_count = 0
        service_id = "it"
        # stop
        kind = "backup"
        service_id = "it"
        stopped = true
        """#,
    "chat": #"""
        # start
        is_running = true
        kind = "chat"
        last_message_id = 0
        message_count = 0
        networks[0].address = *
        networks[0].interface = "ETHERNET"
        nickname = null
        room = "Lounge"
        service_id = "it"
        typing = []
        users = []
        zone = "*"
        # send_message
        sent = true
        service_id = "it"
        # send_message
        error: The message is empty.
        # send_message
        error: 'text' or 'runs' is required for send_message.
        # send_message
        error: This is not a picture that AfterTalk can open.
        # list_messages
        messages[0].date = *
        messages[0].id = 2
        messages[0].kind = "action"
        messages[0].nickname = "Contract"
        messages[0].text = "waves"
        messages[1].date = *
        messages[1].id = 3
        messages[1].kind = "left"
        messages[1].nickname = "Contract"
        messages[1].text = ""
        service_id = "it"
        # list_messages
        error: Invalid limit 0; expected a whole number from 1 to 500.
        # dance
        error: Unsupported action 'dance' for service kind 'chat'.
        # status
        is_running = true
        kind = "chat"
        last_message_id = 3
        message_count = 1
        networks[0].address = *
        networks[0].interface = "ETHERNET"
        nickname = null
        room = "Lounge"
        service_id = "it"
        typing = []
        users[0].is_idle = false
        users[0].is_online = false
        users[0].last_active = *
        users[0].nickname = "Contract"
        zone = "*"
        # stop
        kind = "chat"
        service_id = "it"
        stopped = true
        """#,
    "macip": #"""
        # start
        active_tcp = 0
        active_udp = 0
        dns_server = "10.0.0.53"
        gateway_ip = "192.168.199.1"
        gateway_name = "Gateway"
        is_running = true
        kind = "macip"
        leases = []
        mode = "shared"
        networks[0].address = *
        networks[0].interface = "ETHERNET"
        service_id = "it"
        subnet = "192.168.199.0/24"
        total_bytes_rx = 0
        total_bytes_tx = 0
        total_packets_rx = 0
        total_packets_tx = 0
        # dance
        error: Unsupported action 'dance' for service kind 'macip'.
        # status
        active_tcp = 0
        active_udp = 0
        dns_server = "10.0.0.53"
        gateway_ip = "192.168.199.1"
        gateway_name = "Gateway"
        is_running = true
        kind = "macip"
        leases = []
        mode = "shared"
        networks[0].address = *
        networks[0].interface = "ETHERNET"
        service_id = "it"
        subnet = "192.168.199.0/24"
        total_bytes_rx = 0
        total_bytes_tx = 0
        total_packets_rx = 0
        total_packets_tx = 0
        # stop
        kind = "macip"
        service_id = "it"
        stopped = true
        """#,
    "netboot": #"""
        # start
        afp_connected_clients = 0
        afp_port = *
        afp_running = true
        apple2.enabled = false
        apple2.is_running = false
        bsdp_clients = 0
        bsdp_port = *
        client_shadows = []
        images = []
        images_count = 0
        is_running = true
        kind = "netboot"
        netboot1_enabled = false
        ppc_enabled = true
        server_ip = "127.0.0.1"
        service_id = "it"
        tftp_port = *
        tftp_transfers = 0
        # reload_images
        apple2_boot_files = []
        images = []
        images_count = 0
        service_id = "it"
        # list_images
        apple2_boot_files = []
        client_shadows = []
        images = []
        images_count = 0
        service_id = "it"
        # dance
        error: Unsupported action 'dance' for service kind 'netboot'.
        # status
        afp_connected_clients = 0
        afp_port = *
        afp_running = true
        apple2.enabled = false
        apple2.is_running = false
        bsdp_clients = 0
        bsdp_port = *
        client_shadows = []
        images = []
        images_count = 0
        is_running = true
        kind = "netboot"
        netboot1_enabled = false
        ppc_enabled = true
        server_ip = "127.0.0.1"
        service_id = "it"
        tftp_port = *
        tftp_transfers = 0
        # stop
        kind = "netboot"
        service_id = "it"
        stopped = true
        """#,
    "p2p": #"""
        # start
        connected_relays = 1
        display_name = "Contract"
        fingerprint = *
        is_running = true
        kind = "p2p"
        lobby.is_on = true
        lobby.nodes = []
        lobby.peer_count = 0
        peer_code = *
        service_id = "it"
        trusted_peer_count = 0
        zone_name = "Garden"
        # dance
        error: Unsupported action 'dance' for service kind 'p2p'.
        # status
        connected_relays = 1
        display_name = "Contract"
        fingerprint = *
        is_running = true
        kind = "p2p"
        lobby.is_on = true
        lobby.nodes = []
        lobby.peer_count = 0
        peer_code = *
        service_id = "it"
        trusted_peer_count = 0
        zone_name = "Garden"
        # stop
        kind = "p2p"
        service_id = "it"
        stopped = true
        """#,
    "packet_monitor": #"""
        # start
        active_filters[0] = "NBP"
        buffered_count = 0
        interface = "ETHERNET"
        is_capturing = true
        mode = "Raw EtherTalk"
        recent_packets = []
        selected_packet_id = null
        total_captured = 0
        # clear
        action = "clear"
        ok = true
        service_id = "it"
        # select_packet
        selected_packet_id = 3
        service_id = "it"
        # set_filters
        action = "set_filters"
        active_filters[0] = "ATP"
        ok = true
        service_id = "it"
        # dance
        error: Unsupported action 'dance' for service kind 'packet_monitor'.
        # status
        active_filters[0] = "ATP"
        buffered_count = 0
        interface = "ETHERNET"
        is_capturing = true
        mode = "Raw EtherTalk"
        recent_packets = []
        selected_packet_id = 3
        total_captured = 0
        # stop
        kind = "packet_monitor"
        service_id = "it"
        stopped = true
        """#,
    "print_server": #"""
        # start
        config.bound_printers[0].address = *
        config.bound_printers[0].interface = "ETHERNET"
        config.bound_printers[0].name = "Paper"
        config.bound_printers[0].nbp_type = "LaserWriter"
        config.bound_printers[0].type = "laserwriter"
        config.green_bar = false
        config.lpr_bind_host = "127.0.0.1"
        config.lpr_enabled = true
        config.lpr_port = *
        config.networks[0].address = *
        config.networks[0].interface = "ETHERNET"
        config.output_mode = "pdf"
        config.pap_enabled = true
        config.peers_only = false
        config.printer_name = "Paper"
        config.printer_types[0] = "laserwriter"
        config.zone = "*"
        kind = "print_server"
        recent_jobs = []
        service_id = "it"
        # list_jobs
        jobs = []
        service_id = "it"
        # dance
        error: Unsupported action 'dance' for service kind 'print_server'.
        # status
        config.bound_printers[0].address = *
        config.bound_printers[0].interface = "ETHERNET"
        config.bound_printers[0].name = "Paper"
        config.bound_printers[0].nbp_type = "LaserWriter"
        config.bound_printers[0].type = "laserwriter"
        config.green_bar = false
        config.lpr_bind_host = "127.0.0.1"
        config.lpr_enabled = true
        config.lpr_port = *
        config.networks[0].address = *
        config.networks[0].interface = "ETHERNET"
        config.output_mode = "pdf"
        config.pap_enabled = true
        config.peers_only = false
        config.printer_name = "Paper"
        config.printer_types[0] = "laserwriter"
        config.zone = "*"
        kind = "print_server"
        recent_jobs = []
        service_id = "it"
        # stop
        kind = "print_server"
        service_id = "it"
        stopped = true
        """#,
    "retro_proxy": #"""
        # start
        active_connections = 0
        bind_host = "127.0.0.1"
        http_port = *
        is_running = true
        kind = "retro_proxy"
        max_image_width = 640
        recent_logs = []
        service_id = "it"
        tls_active_listeners = 1
        tls_active_sessions = 0
        tls_running = true
        tls_total_bytes = 0
        tls_total_sessions = 0
        total_bytes_transferred = 0
        total_requests = 0
        transcode_modern_images = true
        transform_mode = "passthrough"
        upgrade_http_to_https = true
        wayback_date = "19991231"
        # clear_log
        action = "clear_log"
        ok = true
        service_id = "it"
        # get_logs
        count = 0
        logs = []
        service_id = "it"
        # update_config
        active_connections = 0
        bind_host = "127.0.0.1"
        http_port = *
        is_running = true
        kind = "retro_proxy"
        max_image_width = 320
        recent_logs = []
        service_id = "it"
        tls_active_listeners = 1
        tls_active_sessions = 0
        tls_running = true
        tls_total_bytes = 0
        tls_total_sessions = 0
        total_bytes_transferred = 0
        total_requests = 0
        transcode_modern_images = true
        transform_mode = "passthrough"
        upgrade_http_to_https = true
        wayback_date = "19991231"
        # dance
        error: Unsupported action 'dance' for service kind 'retro_proxy'.
        # status
        active_connections = 0
        bind_host = "127.0.0.1"
        http_port = *
        is_running = true
        kind = "retro_proxy"
        max_image_width = 320
        recent_logs = []
        service_id = "it"
        tls_active_listeners = 1
        tls_active_sessions = 0
        tls_running = true
        tls_total_bytes = 0
        tls_total_sessions = 0
        total_bytes_transferred = 0
        total_requests = 0
        transcode_modern_images = true
        transform_mode = "passthrough"
        upgrade_http_to_https = true
        wayback_date = "19991231"
        # stop
        kind = "retro_proxy"
        service_id = "it"
        stopped = true
        """#,
    "router": #"""
        # start
        blocked = []
        counters.bogus_source_drops = 0
        counters.checksum_drops = 0
        counters.dropped = 0
        counters.firewall_drops = 0
        counters.forwarded = 0
        counters.hop_limit_drops = 0
        counters.local_delivered = 0
        counters.no_route_drops = 0
        kind = "router"
        phase1_transition_routing = false
        ports[0].address = *
        ports[0].default_zone = "Lab"
        ports[0].dropped_packets = 0
        ports[0].forwarded_packets = 0
        ports[0].id = "ETHERNET"
        ports[0].interface = "ETHERNET"
        ports[0].is_active = true
        ports[0].is_extended = true
        ports[0].is_seeded = true
        ports[0].kind = "UDP Ethernet (QEMU)"
        ports[0].local_delivered_packets = 0
        ports[0].network_range = "100-105"
        ports[0].phase1_transition_enabled = false
        ports[0].problem = null
        ports[0].rx_packets = 0
        ports[0].seed_mode = "Seed"
        ports[0].tx_packets = *
        ports[0].zones[0] = "Lab"
        routes[0].hops = 0
        routes[0].is_extended = true
        routes[0].next_hop = null
        routes[0].port_id = "ETHERNET"
        routes[0].range = "100-105"
        routes[0].state = "Good"
        routes[0].zones[0] = "Lab"
        service_id = "it"
        zones[0] = "Lab"
        # broadcast_rtmp
        action = "broadcast_rtmp"
        ok = true
        service_id = "it"
        # dance
        error: Unsupported action 'dance' for service kind 'router'.
        # status
        blocked = []
        counters.bogus_source_drops = 0
        counters.checksum_drops = 0
        counters.dropped = 0
        counters.firewall_drops = 0
        counters.forwarded = 0
        counters.hop_limit_drops = 0
        counters.local_delivered = 0
        counters.no_route_drops = 0
        kind = "router"
        phase1_transition_routing = false
        ports[0].address = *
        ports[0].default_zone = "Lab"
        ports[0].dropped_packets = 0
        ports[0].forwarded_packets = 0
        ports[0].id = "ETHERNET"
        ports[0].interface = "ETHERNET"
        ports[0].is_active = true
        ports[0].is_extended = true
        ports[0].is_seeded = true
        ports[0].kind = "UDP Ethernet (QEMU)"
        ports[0].local_delivered_packets = 0
        ports[0].network_range = "100-105"
        ports[0].phase1_transition_enabled = false
        ports[0].problem = null
        ports[0].rx_packets = 0
        ports[0].seed_mode = "Seed"
        ports[0].tx_packets = *
        ports[0].zones[0] = "Lab"
        routes[0].hops = 0
        routes[0].is_extended = true
        routes[0].next_hop = null
        routes[0].port_id = "ETHERNET"
        routes[0].range = "100-105"
        routes[0].state = "Good"
        routes[0].zones[0] = "Lab"
        service_id = "it"
        zones[0] = "Lab"
        # stop
        kind = "router"
        service_id = "it"
        stopped = true
        """#,
    "time_server": #"""
        # start
        kind = "time_server"
        service_id = "it"
        sntp.host = "127.0.0.1"
        sntp.invalid_packets = 0
        sntp.is_running = true
        sntp.port = *
        sntp.requests_served = 0
        timelord.invalid_requests = 0
        timelord.is_running = true
        timelord.networks[0].address = *
        timelord.networks[0].interface = "ETHERNET"
        timelord.requests_served = 0
        timelord.server_name = "Clock"
        timelord.time_zone_mode = "local"
        # dance
        error: Unsupported action 'dance' for service kind 'time_server'.
        # status
        kind = "time_server"
        service_id = "it"
        sntp.host = "127.0.0.1"
        sntp.invalid_packets = 0
        sntp.is_running = true
        sntp.port = *
        sntp.requests_served = 0
        timelord.invalid_requests = 0
        timelord.is_running = true
        timelord.networks[0].address = *
        timelord.networks[0].interface = "ETHERNET"
        timelord.requests_served = 0
        timelord.server_name = "Clock"
        timelord.time_zone_mode = "local"
        # stop
        kind = "time_server"
        service_id = "it"
        stopped = true
        """#,
    "without service": #"""
        # netboot list_images
        apple2_boot_files = []
        client_shadows = []
        images = []
        images_count = 0
        images_dir = "FOLDER"
        # retro_proxy list_presets
        presets[0].display_name = "IRC — Libera.Chat (:6667 -> :6697)"
        presets[0].id = "irc"
        presets[0].local_port = 6667
        presets[0].remote_host = "irc.libera.chat"
        presets[0].remote_port = 6697
        presets[0].starttls = "none"
        presets[1].display_name = "IMAPS — Mail (:1143 -> :993)"
        presets[1].id = "imaps"
        presets[1].local_port = 1143
        presets[1].remote_host = "imap.gmail.com"
        presets[1].remote_port = 993
        presets[1].starttls = "none"
        presets[2].display_name = "POP3S — Mail (:1110 -> :995)"
        presets[2].id = "pop3s"
        presets[2].local_port = 1110
        presets[2].remote_host = "pop.gmail.com"
        presets[2].remote_port = 995
        presets[2].starttls = "none"
        presets[3].display_name = "SMTPS — Mail (:1465 -> :465)"
        presets[3].id = "smtps"
        presets[3].local_port = 1465
        presets[3].remote_host = "smtp.gmail.com"
        presets[3].remote_port = 465
        presets[3].starttls = "none"
        presets[4].display_name = "SMTP STARTTLS — Mail (:1587 -> :587)"
        presets[4].id = "smtp-starttls"
        presets[4].local_port = 1587
        presets[4].remote_host = "smtp.gmail.com"
        presets[4].remote_port = 587
        presets[4].starttls = "smtp"
        presets[5].display_name = "NNTPS — Usenet (:1119 -> :563)"
        presets[5].id = "nntps"
        presets[5].local_port = 1119
        presets[5].remote_host = "news.eternal-september.org"
        presets[5].remote_port = 563
        presets[5].starttls = "none"
        # backup list_snapshots
        count = 0
        destination = "FOLDER/none"
        snapshots = []
        # backup list_snapshots
        error: 'destination' is required for stateless backup list_snapshots.
        # time_server list_images
        error: Managed service 'time_server' not found.
        """#,
]

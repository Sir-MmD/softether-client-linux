#!/bin/bash

# senvpn.sh - SoftEther VPN Client Wrapper for Linux
# Author: Antigravity
# Description: A user-friendly wrapper for SoftEther VPN client with routing management.

# --- Configuration ---
VPNCLIENT_DIR="/home/mmd/Downloads/vpnclient"
VPNCMD="$VPNCLIENT_DIR/vpncmd"
VPNCLIENT="$VPNCLIENT_DIR/vpnclient"
VPN_NIC="vpn"
VPN_INTERFACE="vpn_${VPN_NIC}"

# Check for root
if [[ $EUID -ne 0 ]]; then
   echo "This script must be run as root."
   exit 1
fi

# --- Dependencies Check ---
check_deps() {
    local missing_deps=()
    
    if [[ ! -x "$VPNCMD" ]]; then
        whiptail --title "Error" --msgbox "SoftEther vpncmd not found at:\n$VPNCMD\nPlease check the path." 10 60
        exit 1
    fi

    if ! command -v whiptail &> /dev/null; then
        echo "whiptail is required but not installed."
        exit 1
    fi

    if ! command -v ip &> /dev/null; then
        missing_deps+=("iproute2")
    fi

    # Check for DHCP client (either dhclient or dhcpcd)
    if command -v dhclient &> /dev/null; then
        DHCP_CLIENT="dhclient"
    elif command -v dhcpcd &> /dev/null; then
        DHCP_CLIENT="dhcpcd"
    else
        missing_deps+=("dhclient or dhcpcd")
    fi

    if [ ${#missing_deps[@]} -ne 0 ]; then
        whiptail --title "Missing Dependencies" --msgbox "The following dependencies are missing:\n${missing_deps[*]}\nPlease install them." 10 60
        exit 1
    fi
}

# --- UI Functions ---
# Function to get input using whiptail
get_input() {
    local title="$1"
    local prompt="$2"
    local default="$3"
    local result

    result=$(whiptail --title "$title" --inputbox "$prompt" 10 60 "$default" 3>&1 1>&2 2>&3)
    exitstatus=$?
    if [ $exitstatus = 0 ]; then
        echo "$result"
    else
        return 1
    fi
}

get_password() {
    local title="$1"
    local prompt="$2"
    local result

    result=$(whiptail --title "$title" --passwordbox "$prompt" 10 60 3>&1 1>&2 2>&3)
    exitstatus=$?
    if [ $exitstatus = 0 ]; then
        echo "$result"
    else
        return 1
    fi
}

# --- Logging ---
LOG_FILE="/tmp/senvpn.log"
exec > >(tee -a "$LOG_FILE") 2>&1

echo "--- Starting senvpn.sh at $(date) ---"

# --- Global Vars ---
# Determine real user home if running as sudo
if [ -n "$SUDO_USER" ]; then
    REAL_HOME=$(getent passwd "$SUDO_USER" | cut -d: -f6)
else
    REAL_HOME="$HOME"
fi

CONFIG_DIR="$REAL_HOME/.config/senvpn"
PROFILES_DIR="$CONFIG_DIR/profiles"

mkdir -p "$PROFILES_DIR"
chown -R "$SUDO_USER" "$CONFIG_DIR" 2>/dev/null

# --- Helper Functions ---
start_vpn_client() {
    if ! pgrep -x "vpnclient" > /dev/null; then
        echo "Starting vpnclient..."
        "$VPNCLIENT" start >> "$LOG_FILE" 2>&1
        sleep 2
        
        # Verify it started
        if ! pgrep -x "vpnclient" > /dev/null; then
            whiptail --title "Error" --msgbox "Failed to start vpnclient used command:\n$VPNCLIENT start" 10 60
            exit 1
        fi
    fi
}

run_vpncmd() {
    local cmd="$1"
    "$VPNCMD" localhost /CLIENT /CMD $cmd
}

cleanup() {
    echo ""
    echo "--- Disconnecting and Cleaning Up ---"
    
    # 1. Restore Routing
    if [ -n "$OLD_GW" ]; then
        echo "Restoring default gateway to $OLD_GW..." >> "$LOG_FILE"
        # Remove ALL default routes to be clean
        while ip route del default >/dev/null 2>&1; do :; done
        
        # Restore original
        ip route add default via "$OLD_GW" >> "$LOG_FILE" 2>&1
    fi
    
    if [ -n "$SERVER_IP" ] && [ -n "$OLD_GW" ]; then
        echo "Removing static route to VPN server..." >> "$LOG_FILE"
        ip route del "$SERVER_IP" via "$OLD_GW" >> "$LOG_FILE" 2>&1
    fi

    # 2. Stop VPN Connection
    if [ -n "$ACCOUNT_NAME" ]; then
        echo "Disconnecting VPN account..."
        run_vpncmd "AccountDisconnect $ACCOUNT_NAME" > /dev/null 2>&1
        sleep 1
        run_vpncmd "AccountDelete $ACCOUNT_NAME" > /dev/null 2>&1
    fi

    # 3. Release DHCP
    if [ "$DHCP_CLIENT" == "dhclient" ]; then
        dhclient -x -pf "/var/run/dhclient.$VPN_INTERFACE.pid" 2>/dev/null
    elif [ "$DHCP_CLIENT" == "dhcpcd" ]; then
         dhcpcd -k "$VPN_INTERFACE" >> "$LOG_FILE" 2>&1
    fi

    echo "Cleanup complete."
    exit 0
}

# --- Profile Management ---
save_profile() {
    local name="$1"
    local file="$PROFILES_DIR/$name.conf"
    
    if [ -f "$file" ]; then
        if ! whiptail --title "Overwrite" --yesno "Profile '$name' already exists. Overwrite?" 10 60; then
            return 1
        fi
    fi

    cat > "$file" <<EOF
SERVER_IP="$SERVER_IP"
SERVER_PORT="$SERVER_PORT"
HUB_NAME="$HUB_NAME"
USERNAME="$USERNAME"
PASSWORD="$PASSWORD"
EOF
    
    chmod 600 "$file"
    if [ -n "$SUDO_USER" ]; then
        chown "$SUDO_USER" "$file"
    fi
    
    whiptail --title "Saved" --msgbox "Profile '$name' saved successfully." 10 60
}

load_profile() {
    local file="$1"
    if [ -f "$file" ]; then
        source "$file"
        return 0
    fi
    return 1
}

# --- Recovery Functions ---
check_active_connection() {
    # Returns "AccountName|ServerIP" if connected, else empty
    # We parse AccountList. 
    # Logic: Find "Status |Connected", then find the Name and Hostname associated with it.
    # SoftEther output is multiline blocks.
    
    # We can use vpncmd's CSV output for easier parsing if available? No, default is table.
    # Let's use a robust awk/grep approach.
    
    # Get list of accounts
    local raw_list
    raw_list=$("$VPNCMD" localhost /CLIENT /CMD AccountList)
    
    # Iterate lines? 
    # Or just loop known account names? We usually use 'wrapper_temp_account' but user might have others?
    # The requirement is "if it already connected", likely referring to OUR account or ANY?
    # "ask user to disconnect". Let's assume ANY connected account on the 'vpn' NIC could cause issues.
    
    # Simple check for our specific account first, as that's 99% of cases
    local acc_name="wrapper_temp_account"
    local raw_info
    raw_info=$("$VPNCMD" localhost /CLIENT /CMD AccountGet "$acc_name")
    local status
    status=$(echo "$raw_info" | grep "Status" | awk -F '|' '{print $2}' | xargs)
    
    if [ "$status" == "Connected" ]; then
        local server_host
        server_host=$(echo "$raw_info" | grep "VPN Server Hostname" | awk -F '|' '{print $2}' | cut -d: -f1 | xargs)
        echo "$acc_name|$server_host"
        return 0
    fi
    
    return 1
}

recover_gateway_from_route() {
    local target_ip="$1"
    # Look for: "1.2.3.4 via 192.168.1.1 dev eth0 ..."
    # ip route show 1.2.3.4
    local route_info
    route_info=$(ip route show "$target_ip" | head -n 1)
    
    if echo "$route_info" | grep -q "via"; then
        echo "$route_info" | awk '{print $3}'
    else
        # Maybe it's directly connected? 
        # But we need a gateway to restore Default Route.
        # If it was "via <gw>", we are good.
        echo ""
    fi
}

# --- Connection Logic ---
connect_vpn() {
    # 0. Check for existing connection
    local active_conn
    active_conn=$(check_active_connection)
    
    if [ -n "$active_conn" ]; then
        local acc_name="${active_conn%%|*}"
        local server_ip="${active_conn##*|}"
        
        if whiptail --title "Active Connection" --yesno "VPN is already connected!\nAccount: $acc_name\nServer: $server_ip\n\nDo you want to disconnect, restore routes, and reconnect?" 12 60; then
             whiptail --title "Restoring" --infobox "Recovering gateway and disconnecting..." 8 60
             
             # Attempt to recover gateway
             local recovered_gw
             recovered_gw=$(recover_gateway_from_route "$server_ip")
             
             if [ -n "$recovered_gw" ]; then
                 echo "Recovered Gateway: $recovered_gw" >> "$LOG_FILE"
                 OLD_GW="$recovered_gw"
             else
                 # Fallback? Try to guess from existing default? 
                 # If VPN is default, strict routing is via VPN.
                 # But we might have the specific route for Server IP still.
                 echo "Could not recover gateway from route to $server_ip" >> "$LOG_FILE"
             fi
             
             # Disconnect and Cleanup
             ACCOUNT_NAME="$acc_name" # Set for cleanup
             run_vpncmd "AccountDisconnect $ACCOUNT_NAME" >> "$LOG_FILE" 2>&1
             run_vpncmd "AccountDelete $ACCOUNT_NAME" >> "$LOG_FILE" 2>&1
             
             # Restore Routes
             cleanup # This uses OLD_GW if set
             
             # Wait a sec
             sleep 2
        else
             return
        fi
    fi

    ACCOUNT_NAME="wrapper_temp_account"
    
    start_vpn_client

    whiptail --title "Connecting" --infobox "Configuring VPN Client...\nTarget: $SERVER_IP:$SERVER_PORT" 8 60

    # 1. Create NIC
    run_vpncmd "NicCreate $VPN_NIC" >> "$LOG_FILE" 2>&1

    # 2. Cleanup old
    run_vpncmd "AccountDisconnect $ACCOUNT_NAME" >> "$LOG_FILE" 2>&1
    sleep 1
    run_vpncmd "AccountDelete $ACCOUNT_NAME" >> "$LOG_FILE" 2>&1

    # 3. Create Account
    OUTPUT=$(run_vpncmd "AccountCreate $ACCOUNT_NAME /SERVER:$SERVER_IP:$SERVER_PORT /HUB:$HUB_NAME /USERNAME:$USERNAME /NIC:$VPN_NIC" 2>&1)
    echo "$OUTPUT" >> "$LOG_FILE"
    if echo "$OUTPUT" | grep -q "Error"; then
        whiptail --title "Error" --msgbox "Failed to create VPN account.\n\n$OUTPUT" 20 70
        return 1
    fi

    # 4. Set Password
    run_vpncmd "AccountPasswordSet $ACCOUNT_NAME /PASSWORD:$PASSWORD /TYPE:standard" >> "$LOG_FILE" 2>&1

    # 5. Connect
    whiptail --title "Connecting" --infobox "Connecting to server..." 8 60
    run_vpncmd "AccountConnect $ACCOUNT_NAME" >> "$LOG_FILE" 2>&1
    
    # Wait for status
    attempts=0
    max_attempts=30
    STATE="Unknown"
    while [ $attempts -lt $max_attempts ]; do
        # Use AccountList, it seemed consistent in manual test
        # Format:
        # VPN Connection Setting Name |wrapper_temp_account
        # Status                      |Connected
        
        RAW_LIST=$("$VPNCMD" localhost /CLIENT /CMD AccountList)
        # Parse Status using awk -F '|'
        STATE=$(echo "$RAW_LIST" | grep -A 5 "VPN Connection Setting Name |$ACCOUNT_NAME" | grep "Status" | awk -F '|' '{print $2}' | xargs)
        
        if [ "$STATE" == "Connected" ]; then
            break
        fi
        
        if [[ "$STATE" == "Access Denied" ]]; then
            whiptail --title "Connection Error" --msgbox "Connection failed: Access Denied." 10 60
            run_vpncmd "AccountDelete $ACCOUNT_NAME" >> "$LOG_FILE" 2>&1
            return 1
        fi

        sleep 1
        attempts=$((attempts+1))
    done

    if [ "$STATE" != "Connected" ]; then
        DETAILS=$("$VPNCMD" localhost /CLIENT /CMD AccountList)
        whiptail --title "Connection Failed" --msgbox "Could not connect to VPN.\nFinal Status: $STATE\n\nDetails:\n$DETAILS" 20 70
        run_vpncmd "AccountDelete $ACCOUNT_NAME" >> "$LOG_FILE" 2>&1
        return 1
    fi

    # 6. IP & Routing
    whiptail --title "Obtaining IP" --infobox "Requesting IP via DHCP ($DHCP_CLIENT)..." 8 60
    
    if [ "$DHCP_CLIENT" == "dhclient" ]; then
        dhclient -r "$VPN_INTERFACE" >> "$LOG_FILE" 2>&1
        dhclient -v "$VPN_INTERFACE" >> "$LOG_FILE" 2>&1
    elif [ "$DHCP_CLIENT" == "dhcpcd" ]; then
        # -k releases, -w waits for IP
        dhcpcd -k "$VPN_INTERFACE" >> "$LOG_FILE" 2>&1
        dhcpcd "$VPN_INTERFACE" >> "$LOG_FILE" 2>&1
    fi
    
    if ! ip addr show "$VPN_INTERFACE" | grep "inet" > /dev/null; then
        whiptail --title "Error" --msgbox "DHCP failed. No IP address assigned." 10 60
        cleanup
    fi

    whiptail --title "Routing" --infobox "Checking Routing Table..." 8 60
    
    # Pre-connect Route Check
    CURRENT_DEFAULT_INT=$(ip route show | grep default | awk '{print $5}' | head -n 1)
    if [[ "$CURRENT_DEFAULT_INT" == "$VPN_INTERFACE" ]]; then
         whiptail --title "Warning" --msgbox "It seems you are already using the VPN interface as default route!\nAborting to prevent routing loops." 10 60
         cleanup
    fi

    # Get current default gateway
    # format: default via 192.168.1.1 dev eth0 proto dhcp ...
    OLD_GW=$(ip route show | grep default | awk '{print $3}' | head -n 1)
    OLD_DEV=$(ip route show | grep default | awk '{print $5}' | head -n 1)
    
    echo "Detected Original Gateway: $OLD_GW on $OLD_DEV" >> "$LOG_FILE"

    if [ -z "$OLD_GW" ]; then
        whiptail --title "Warning" --msgbox "No default gateway found! Cannot set up redirect." 10 60
    else
        # Trap cleanup signals (Include SIGTSTP for Ctrl+Z as requested)
        trap cleanup SIGINT SIGTERM SIGTSTP EXIT

        echo "Adding static route to VPN Server $SERVER_IP via $OLD_GW" >> "$LOG_FILE"
        ip route add "$SERVER_IP" via "$OLD_GW" dev "$OLD_DEV" >> "$LOG_FILE" 2>&1
        
        echo "Updating Default Route..." >> "$LOG_FILE"
        # Delete the original default route so VPN becomes the only/primary one
        ip route del default via "$OLD_GW" >> "$LOG_FILE" 2>&1
        
        # Verify if new default route exists (from DHCP). If not, we might be in trouble.
        # Check if we have A default route
        if ! ip route show | grep -q default; then
            echo "No default route found after deleting original. Attempting to add VPN as default..." >> "$LOG_FILE"
            # Attempt to find VPN gateway or interface route
            # Usually strict append to interface:
            ip route add default dev "$VPN_INTERFACE" >> "$LOG_FILE" 2>&1
        fi
    fi

    # Connected Loop
    while true; do
        if ! whiptail --title "VPN Connected" --yesno "VPN is Connected.\n\nServer: $SERVER_IP\nIP: $(ip -4 addr show $VPN_INTERFACE | grep inet | awk '{print $2}')\n\nOriginal GW: $OLD_GW\n\nSelect 'No' or press Esc to Disconnect and Restore Routes." 10 60; then
            break
        fi
    done

    cleanup
}

# --- Menus ---
input_server_details() {
    SERVER_IP=$(get_input "Server Settings" "Enter VPN Server IP:" "$SERVER_IP") || return 1
    SERVER_PORT=$(get_input "Server Settings" "Enter VPN Server Port:" "${SERVER_PORT:-443}") || return 1
    HUB_NAME=$(get_input "Server Settings" "Enter Virtual Hub Name:" "${HUB_NAME:-DEFAULT}") || return 1
    USERNAME=$(get_input "Auth Settings" "Enter Username:" "$USERNAME") || return 1
    PASSWORD=$(get_password "Auth Settings" "Enter Password:") || return 1
    return 0
}

menu_profiles() {
    # Build list of profiles
    local profiles=()
    while IFS= read -r file; do
        if [ -f "$file" ]; then
             name=$(basename "$file" .conf)
             profiles+=("$name" "")
        fi
    done < <(find "$PROFILES_DIR" -name "*.conf" 2>/dev/null | sort)

    if [ ${#profiles[@]} -eq 0 ]; then
        whiptail --title "Profiles" --msgbox "No saved profiles found." 10 60
        return
    fi

    local choice
    choice=$(whiptail --title "Select Profile" --menu "Choose a profile to connect:" 20 60 10 "${profiles[@]}" 3>&1 1>&2 2>&3)
    
    if [ $? -eq 0 ]; then
        load_profile "$PROFILES_DIR/$choice.conf"
        connect_vpn
    fi
}

menu_delete_profile() {
    local profiles=()
    while IFS= read -r file; do
        name=$(basename "$file" .conf)
        profiles+=("$name" "")
    done < <(find "$PROFILES_DIR" -name "*.conf" 2>/dev/null | sort)

    if [ ${#profiles[@]} -eq 0 ]; then
        whiptail --title "Delete Profile" --msgbox "No profiles to delete." 10 60
        return
    fi
    
    local choice
    choice=$(whiptail --title "Delete Profile" --menu "Choose a profile to DELETE:" 20 60 10 "${profiles[@]}" 3>&1 1>&2 2>&3)
    
    if [ $? -eq 0 ]; then
        if whiptail --title "Confirm" --yesno "Are you sure you want to delete '$choice'?" 10 60; then
            rm "$PROFILES_DIR/$choice.conf"
            whiptail --title "Deleted" --msgbox "Profile deleted." 10 60
        fi
    fi
}

main() {
    check_deps
    
    while true; do
        CHOICE=$(whiptail --title "SoftEther VPN Wrapper" --menu "Main Menu" 15 60 4 \
            "1" "Connect (New / Manual)" \
            "2" "Saved Profiles" \
            "3" "Delete Profile" \
            "4" "Exit" 3>&1 1>&2 2>&3)
            
        EXIT_STATUS=$?
        if [ $EXIT_STATUS -ne 0 ]; then exit 0; fi
        
        case $CHOICE in
            1)
                # Clear vars for new connection
                SERVER_IP="" SERVER_PORT="" HUB_NAME="" USERNAME="" PASSWORD=""
                if input_server_details; then
                    if whiptail --title "Save Profile" --yesno "Do you want to save this connection as a profile?" 10 60; then
                        PNAME=$(get_input "Save Profile" "Enter Profile Name:" "MyVPN")
                        if [ -n "$PNAME" ]; then
                            save_profile "$PNAME"
                        fi
                    fi
                    connect_vpn
                fi
                ;;
            2)
                menu_profiles
                ;;
            3)
                menu_delete_profile
                ;;
            4)
                exit 0
                ;;
        esac
    done
}

main

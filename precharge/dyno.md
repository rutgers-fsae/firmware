# Dyno RPM/Torque Efficency Test Algorithm

## Overview

The goal is to create an algorithm which tests efficency (mechanical power / electrical power) at various torques and RPMs. The algorithm should live on the precharge board and use CAN to command and read the various torques and RPMS. Before starting to test for efficency values the algorithm should always set the brake speed EEPROM parameter to be 6000.

## Code skeleton

The code should work something like this:

```py
for rpm in range(0, 500, 50):
    request_rpm(rpm) # uses CAN to request a specific amount of RPM

    for torque in range(0, 20, 4):
        request_torque(torque) # uses CAN to request a specific amount of torque
        feedback = get_torque() # uses CAN to read the feedback torque
        elapsed = time.now()
        while abs(feedback - torque) <= 0.10 * abs(torque):
            sleep(0.5)
            if time.now() - elapsed > 5:
                break # after 5 seconds it should be deemed that we cannot achieve the requested torque/rpm combination
        sleep(2) # sleep for 2 seconds to allow for data collection

    for torque in range(20, 150, 13):
        request_torque(torque) # uses CAN to request a specific amount of torque
        feedback = get_torque() # uses CAN to read the feedback torque
        elapsed = time.now()
        while abs(feedback - torque) <= 0.10 * abs(torque):
            sleep(0.5)
            if time.now() - elapsed > 5:
                break # after 5 seconds it should be deemed that we cannot achieve the requested torque/rpm combination
        sleep(2) # sleep for 2 seconds to allow for data collection

for rpm in range(500, 6000, 300):
    request_rpm(rpm) # uses CAN to request a specific amount of RPM

    for torque in range(0, 20, 4):
        request_torque(torque) # uses CAN to request a specific amount of torque
        feedback = get_torque() # uses CAN to read the feedback torque
        elapsed = time.now()
        while abs(feedback - torque) <= 0.10 * abs(torque):
            sleep(0.5)
            if time.now() - elapsed > 5:
                break # after 5 seconds it should be deemed that we cannot achieve the requested torque/rpm combination
        sleep(2) # sleep for 2 seconds to allow for data collection

    for torque in range(20, 150, 13):
        request_torque(torque) # uses CAN to request a specific amount of torque
        feedback = get_torque() # uses CAN to read the feedback torque
        elapsed = time.now()
        while abs(feedback - torque) <= 0.10 * abs(torque):
            sleep(0.5)
            if time.now() - elapsed > 5:
                break # after 5 seconds it should be deemed that we cannot achieve the requested torque/rpm combination
        sleep(2) # sleep for 2 seconds to allow for data collection

```

### Notes:

- When working at 80nm, the sleep time should be 10 seconds and not 2
- You should always reference the Cascadia Manual ('./CAN Protocol (V6_3)-1.pdf')
- Always ask with any questions

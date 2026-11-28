# Project: UID-Based Landing Node Commissioning, Graphics Distribution, and CAN Firmware OTA

You are working on the existing Autinor `landing_node_LCD` firmware repository.

Your task is to extend the existing system so that landing nodes can be individually identified and commissioned using their STM32 hardware UID, receive graphics/menu packs before they have a floor number, receive a floor assignment later, and eventually receive firmware updates over CAN.

This is a real elevator landing-node product. Reliability, backward compatibility, recoverability, and avoiding disruption to the live elevator CAN bus are more important than implementing the quickest solution.

Do not redesign the whole firmware. Preserve the existing architecture wherever possible.

---

## 1. Hardware and existing firmware

The actual target MCU is:

- STM32F103R8T6
- Cortex-M3, 72 MHz
- 64 KB internal Flash
- 20 KB SRAM
- External parallel NAND Flash
- LCD with an 8080 8-bit interface
- LCD and NAND share the data bus on PC0–PC7
- CAN1 uses PB8/PB9 and currently operates at 100 kbit/s on the lift bus.
- USART1 is available on PA9/PA10 through the PROGRAM connector.

The current application and bootloader are located in:

- `firmware/app/`
- `firmware/boot/`

Important existing files:

- `firmware/app/proto.c`
- `firmware/app/proto.h`
- `firmware/app/ican.c`
- `firmware/app/ican.h`
- `firmware/app/config.c`
- `firmware/app/config.h`
- `firmware/app/store.c`
- `firmware/app/store.h`
- `firmware/app/nand.c`
- `firmware/app/nand.h`
- `firmware/boot/boot.c`
- `firmware/boot/flashmap.h`
- `firmware/app/linker.ld`
- `tools/lcd-can-upload.js`
- `tools/lcd-flash-uart.ps1`
- `tools/mk-flash-image.ps1`
- `docs/lcd-node-protocol.md`
- `docs/lcd-node-uart-flash.md`

Read the actual source before making changes. Do not rely exclusively on comments or documentation: some documentation and source definitions appear inconsistent.

### Existing graphics transfer

The application currently receives graphics packs using:

- CAN upload ID: `0x2A0`
- CAN response ID: `0x2A1`
- Existing operations include PING, BEGIN, DATA, END, APPLY, READ, ABORT, BEGIN2, PROGRESS and ARM.
- The existing transfer supports large objects and recovery from missing CAN frames.
- The host tool `tools/lcd-can-upload.js` transfers a pack to a node.
- The graphics store is in external NAND.
- The current protocol does not provide safe individual targeting when several nodes share the bus: all nodes may receive the same upload command and their responses may collide.

Preserve the existing graphics pack format and transfer functionality. Do not break compatibility with existing nodes unnecessarily.

### Existing node address

The application has `floor_base`, currently stored in configuration and used as the node's floor address.

The existing `APPLY_FLOOR` command assigns it.

A node may initially have `floor_base = 0`, meaning it has not yet been commissioned with a floor number.

### Existing bootloader

There is already a small UART bootloader in `firmware/boot/boot.c`.

It currently:

- Runs before the application.
- Listens for a UART update request.
- Receives an application image.
- Writes the application Flash region.
- Checks CRC32.
- Jumps to the application if its vector table looks valid.
- Supports a normal short boot wait and a longer wait controlled by a configuration flag.

However, it currently has no CAN firmware-update transport. Its update implementation must be audited carefully before being extended.

---

## 2. Permanent identity: STM32 hardware UID

Implement a permanent node identity based on the STM32 factory-programmed 96-bit unique device ID.

Use the correct UID address and access method for the exact STM32F103R8T6. Verify this against the MCU documentation and do not assume that a UID address used by another STM32 family is correct.

Requirements:

1. Read the complete 96-bit UID.
2. Do not write the UID to Flash or NAND; it is already programmed by the MCU manufacturer.
3. Provide a consistent 12-byte representation and a human-readable hexadecimal representation.
4. Use the full UID for host-side identity and individual node selection.
5. Do not use a shortened UID as the only identity unless there is a documented collision-handling mechanism.
6. Expose the UID through a node identification/diagnostic operation.
7. Include firmware version, floor assignment state, graphics-pack status, and relevant hardware status in the identification response.

The UID is the identity of the physical controller board. It is not the floor number.

A board replacement must therefore appear as a new physical node with a different UID, even if it is installed on the same floor.

---

## 3. Two-stage node commissioning

The system must support nodes that have no floor number assigned.

### Stage A: Initial discovery and graphics commissioning

An installer or host should be able to:

1. Discover all connected nodes.
2. Read their UIDs.
3. Display each node as an individually identifiable physical device.
4. Select one node by UID.
5. Upload the graphics/menu pack to that node only.
6. Verify that the pack was received and committed correctly.
7. Keep the node unassigned if the floor number is not yet known.

A node with `floor_base = 0` must still be discoverable and individually programmable.

Do not require a floor number to upload graphics.

### Stage B: Floor assignment

At a later time, the installer should be able to select a node by UID and assign a floor number.

Requirements:

- Support the existing floor-number range and configuration format unless a justified change is necessary.
- Persist the floor assignment.
- Return a positive acknowledgement containing the assigned value.
- Verify the stored value after assignment.
- Prevent two nodes from accidentally being assigned the same floor within the same controller/network commissioning operation, unless the system explicitly permits that configuration.
- Allow reassignment if a board is physically moved.
- Do not change the UID when the floor number changes.

### Compatibility

Existing nodes with an already configured `floor_base` must continue to operate.

New commissioning functionality must not accidentally cause existing nodes to accept graphics intended for another node.

---

## 4. Individual CAN addressing

Design an individual-targeting mechanism based on the UID.

The existing standard CAN identifiers are not large enough to contain a 96-bit UID, so use a properly defined command/data protocol.

Possible approach:

- A discovery request is broadcast.
- Nodes respond with their UID and current configuration.
- A host starts an addressed session by transmitting a target UID.
- Only the node whose complete UID matches the target UID accepts subsequent commands.
- All other nodes ignore the session.
- The selected node responds with its UID or a session identifier so the host can verify the recipient.

You may reuse the existing diagnostic ID `0x7E0` if appropriate, but inspect the existing implementation first and preserve its functionality.

Requirements:

- Do not depend on `floor_base` for initial discovery or initial graphics programming.
- Do not allow several nodes to respond simultaneously to a targeted operation.
- Prevent accidental acceptance of an upload by every node.
- Use a session identifier or equivalent mechanism to prevent stale frames from an earlier transfer being accepted.
- Define timeouts and session cancellation.
- Preserve existing CAN upload behaviour for old nodes where possible.
- Document which messages are broadcast and which are individually addressed.

For a batch operation, the host must transfer to one selected UID at a time. Do not broadcast the complete graphics data stream to every node.

---

## 5. Batch graphics distribution

Extend the host-side tooling so an installer can distribute the same graphics pack to many nodes.

Example:

There are 20 landing nodes on the CAN network. The installer discovers their UIDs and sends the same pack to all 20 nodes.

The host should:

1. Discover the nodes.
2. Display UID, floor assignment, firmware version, and graphics status.
3. Allow selection of all nodes or a subset.
4. Transfer the pack sequentially to each selected UID.
5. Verify each transfer independently.
6. Record success or failure per node.
7. Allow retrying only failed nodes.
8. Allow one node to be updated independently without affecting the others.

Maintain a clear transfer state for every node:

- Discovered
- Selected
- Transferring
- Pack committed
- Verified
- Applied
- Failed
- Not configured

Do not report success merely because DATA frames were transmitted. Confirm the final commit and verification response from the target node.

The existing `PROGRESS` and `ARM` recovery mechanism should be retained or improved, not casually removed.

---

## 6. Firmware update over CAN

I also want the ability to update the actual application firmware through CAN, not only the graphics pack.

The current UART bootloader must remain available as a recovery and factory-programming path.

Design a CAN firmware-update process that works with nodes sharing the same physical CAN bus.

### Desired operation

The host selects a node using its UID.

The selected node then:

1. Receives a firmware-update preparation command.
2. Verifies that the request is addressed to its UID.
3. Enters the bootloader update mode.
4. Receives the firmware image over CAN.
5. Checks image length, target MCU compatibility, firmware version, and CRC.
6. Programs the application region.
7. Verifies the programmed image.
8. Starts the new application only after validation.
9. Reports its new firmware version and UID after reboot.

Other nodes on the same CAN bus must continue normal operation and must not enter bootloader mode.

### Bootloader architecture

Inspect whether it is practical to add CAN reception to the existing bootloader.

The bootloader must be small, independent, and robust. Do not add unnecessary LCD, NAND graphics rendering, or application functionality to it.

A firmware update must never overwrite:

- The bootloader region.
- The configuration/settings page.
- Any reserved Flash region.

The firmware image must be linked for the correct application start address.

### Critical reliability requirement

The STM32F103R8T6 has only 64 KB internal Flash and does not provide a second application bank.

Do not pretend that a normal in-place update is atomic.

Design a safe recovery strategy for interrupted updates and power failures.

At minimum:

- The bootloader must remain intact.
- An incomplete or invalid application must never be executed.
- The bootloader must remain capable of accepting a new firmware image after a failed or interrupted update.
- The UART recovery route must continue working.
- If the application is invalid, the bootloader must not become permanently stuck in a state where it cannot receive another update.
- The host must be able to restart an interrupted update from a known state.
- The firmware must not be marked valid until all validation steps have passed.

Consider whether staging the image in external NAND before programming internal Flash is worthwhile. If you choose this approach, verify that the bootloader can safely access the NAND and that the existing NAND layout and graphics content are not corrupted.

If direct in-place programming is chosen, document clearly that the old application cannot be guaranteed to remain available after a power failure, but that the bootloader must provide a reliable recovery path.

### Image validation

Use CRC32 at minimum, but also define an image header containing:

- Image format/version
- Target MCU or hardware compatibility identifier
- Firmware version
- Image length
- CRC32
- Optional build identifier

Reject images that are too large or intended for an incompatible hardware target.

Do not accept an image merely because its CRC matches. Validate its length, address range, vector table, stack pointer, reset vector, and application entry address.

---

## 7. Important source inconsistencies to investigate first

Before implementing anything, explicitly investigate these points and report your findings.

### A. Flash configuration address mismatch

`firmware/app/config.c` currently defines:

`CFG_BASE = 0x0800FC00`

But `firmware/boot/flashmap.h` defines:

`CONFIG_BASE_ADDR = 0x0801F000`

The stated MCU is an STM32F103R8T6 with 64 KB Flash.

These addresses are inconsistent. Determine the correct physical Flash layout for the exact MCU and correct all relevant files consistently.

Do not change the existing configuration storage format without a migration plan. Preserve vendor data and existing node settings.

### B. Bootloader update safety

Inspect `ota_receive()` and `jump_to_app()` in `firmware/boot/boot.c`.

In particular, determine whether the current bootloader writes the application before the CRC has been fully verified and whether an interrupted update could leave a partially programmed application that is incorrectly treated as valid.

The implementation must not rely only on a plausible stack pointer and reset vector as proof that an image is valid.

Implement an explicit and power-failure-safe image-validity mechanism.

### C. Boot request flag

Inspect the documented stay-in-boot mechanism and verify that it is actually implemented in both application and bootloader.

Do not assume the documentation is correct.

There is also a command-number inconsistency: `firmware/app/proto.h` defines `APPLY_WIPE = 6`. Do not reuse this command for a firmware update request.

Define a new, unambiguous firmware-update preparation operation.

### D. Application Flash size

The declared application region is limited to 47 KB in `flashmap.h`.

The repository contains an existing application binary of approximately 44.8 KB, but that artifact may not represent the current source build.

Build the current source and report:

- Application Flash usage
- Bootloader Flash usage
- Remaining application Flash
- SRAM usage
- Maximum supported firmware image size

Do not silently reduce functionality or overwrite the configuration page to gain space.

If the application cannot accommodate the proposed changes, propose a practical architecture before making large changes.

### E. Existing CAN protocol

Inspect the existing protocol carefully.

Do not break:

- Existing graphics pack transfer
- Existing large-object transfer
- Existing sequence recovery
- Existing node diagnostics
- Existing runtime elevator CAN messages
- Existing floor-address behaviour

Do not use the live elevator CAN bus at a new baud rate. Keep the existing field rate and make any high-speed bench configuration explicit.

---

## 8. Host software and user interface

Inspect the existing GUI and tools before deciding where to add the functionality.

Extend the existing host application where practical rather than creating several disconnected tools.

The operator should be able to see:

- UID
- Assigned floor
- Firmware version
- Graphics pack version/status
- Node online/offline state
- Current operation
- Transfer progress
- Verification result
- Error reason

Provide operations for:

- Discover nodes
- Upload graphics to one UID
- Upload graphics to selected nodes
- Assign or change floor number
- Read node information
- Update firmware on one UID
- Update firmware on selected UIDs
- Retry failed operations

Firmware updates and graphics updates must be separate operations, with clear confirmation before a firmware update begins.

Do not start a firmware update on all nodes simultaneously.

---

## 9. Development and implementation strategy

Work in phases.

### Phase 1 — Audit and architecture

Before modifying code, report:

- Current implementation and protocol flow.
- Exact UID access method.
- Correct Flash layout.
- Bootloader safety problems.
- Available application and bootloader memory.
- Proposed CAN addressing protocol.
- Proposed firmware-update recovery strategy.
- Backward-compatibility risks.

Provide a short design document and protocol message table.

### Phase 2 — UID and commissioning

Implement UID reading and reporting.

Implement UID-targeted discovery and commands.

Implement initial graphics upload to an unassigned node.

Implement later floor assignment.

Keep existing graphics transfer functionality working.

### Phase 3 — Batch graphics transfer

Extend the host tool/GUI to discover nodes and distribute a graphics pack sequentially by UID.

Add per-node verification and retry.

### Phase 4 — Bootloader and firmware update

Only after the preceding phases are tested, implement CAN firmware updating.

Keep UART firmware recovery functional.

Implement explicit image validation and recovery after interrupted updates.

Do not combine graphics-pack storage and firmware-image storage without a clear separation of their formats and ownership.

### Phase 5 — Testing

Provide automated or simulated tests for:

1. One unassigned node discovered by UID.
2. Graphics upload to an unassigned node.
3. Floor assignment after graphics upload.
4. Floor reassignment.
5. Two nodes on the same CAN bus, with only one accepting a targeted graphics upload.
6. Batch upload to several nodes.
7. Retry of one failed node.
8. Firmware update to one UID while other nodes remain in normal operation.
9. Wrong UID target.
10. Wrong image CRC.
11. Wrong image length.
12. Incompatible firmware image.
13. Interrupted firmware transfer.
14. Power loss during Flash programming.
15. Recovery after a failed update using CAN.
16. Recovery using the existing UART route.
17. Existing graphics pack transfer compatibility.
18. Existing runtime elevator CAN communication compatibility.

Do not claim hardware validation based only on a successful compile or simulation.

---
## 10. Preserve and extend the existing packet-transfer protocol

This section is mandatory. Do not replace the existing packet-transfer mechanism with a newly invented protocol.

The current firmware already implements a large-object transfer protocol over Classic CAN. It has been developed to handle graphics objects of several megabytes, including large backgrounds, while recovering from lost CAN frames.

The new UID-addressing and firmware-update functionality must build on this existing transfer design wherever practical.

### A. Existing CAN frame format

The existing protocol uses standard 8-byte CAN frames:

- `0x2A0`: host to node.
- `0x2A1`: node to host.
- `0x2A2`: existing controller-to-node assigned-stops message. Do not interfere with it.

The upload frame is:

- D0: operation code.
- D1: argument or sequence number.
- D2–D7: six bytes of payload.

Preserve the six-byte DATA payload. Do not reduce or change its size unnecessarily.

### B. Existing operations

Preserve the existing operation numbers and behaviour:

| Operation | Code | Purpose |
|---|---:|---|
| PING | 0x01 | Request node identification |
| BEGIN | 0x02 | Begin object transfer with 16-bit length and CRC32 |
| DATA | 0x03 | Transfer six payload bytes |
| END | 0x04 | Finish and verify object |
| APPLY | 0x05 | Apply a stored object/configuration |
| READ | 0x06 | Read stored object |
| ABORT | 0x07 | Abort current transfer |
| BEGIN2 | 0x08 | Begin large object with 32-bit length |
| PROGRESS | 0x09 | Report accepted byte offset |
| ARM | 0x0A | Enable strict sequence-gap handling |

Do not reuse an existing operation number for UID selection, firmware preparation, or another new purpose.

### C. Existing sequence and recovery mechanism

The DATA frame sequence number is an 8-bit value:

`sequence = (byte_offset / 6) & 0xFF`

It starts at zero and wraps after 255.

The host must not assume that transmitting a frame means the node accepted it.

The existing V2.56 transfer mechanism works as follows:

1. Host sends BEGIN or BEGIN2.
2. Node acknowledges the beginning of the object.
3. Host sends ARM.
4. Node acknowledges ARM.
5. Host transmits a window of DATA frames.
6. Host sends PROGRESS.
7. Node returns the actual accepted byte offset.
8. Host resumes from that offset.
9. Host repeats until the complete object has been transmitted.
10. Host sends END with CRC32 when required.
11. Node verifies the object and returns the final ACK or NAK.

If a frame is missing or arrives out of sequence, the node must not store it in the wrong position. It must reject the gap and allow the host to recover using PROGRESS.

Do not revert to the older behaviour that resynchronizes on an arbitrary sequence number and silently shifts the data stream.

### D. Acknowledgement behaviour

Inspect and preserve the existing response semantics.

Current implementation details:

- BEGIN receives an ACK.
- ARM receives an ACK.
- DATA acknowledgements are generated after 16 received DATA frames in the current `proto.c`.
- The ACK detail byte reports the next expected sequence.
- A sequence gap produces NAK detail 9.
- PROGRESS produces response status 5.
- PROGRESS D2–D5 contain the accepted byte offset, little-endian.
- PROGRESS D6 indicates whether the object transfer is open.
- END returns ACK only after the store reports successful completion; errors produce NAK.

Important: the current implementation sends periodic DATA ACKs before the NAND storage operation finishes. These ACKs therefore represent transport reception, not durable object commitment. Preserve this distinction or improve it explicitly. The host must use PROGRESS and the final END response to establish transfer progress and successful commit.

Do not interpret a periodic DATA ACK as proof that the complete object has been stored or verified.

Review the current source and reconcile the older documentation, which describes a four-frame ACK interval, with the current 16-frame implementation. Document the actual final behaviour.

### E. Transfer window and pacing

Inspect the existing host implementation in `tools/lcd-can-upload.js`.

It currently uses configurable transfer windows and smaller sub-bursts to prevent overflowing the node's 32-frame receive queue.

The existing default settings must be preserved or deliberately improved based on testing. Do not simply send thousands of CAN frames continuously.

The host must:

- Use bounded DATA windows.
- Pace sub-bursts.
- Query PROGRESS after a window.
- Resume at the exact accepted byte offset.
- Retry a stalled window.
- Abort after a defined number of failed attempts.
- Report actual committed objects separately from failed objects.

The current source defaults should be checked directly rather than copied from old documentation.

### F. UID addressing must not consume the six DATA bytes

The UID is 96 bits, while the existing CAN frame has only eight bytes.

Do not insert a partial UID into every DATA frame or reduce the six-byte object payload.

Instead, introduce an addressing/session establishment mechanism before the existing object transfer:

1. Host discovers the node and reads its complete UID.
2. Host sends a UID-targeted selection request.
3. The selected node confirms its identity.
4. The selected node establishes a transfer session.
5. Subsequent BEGIN, DATA, END, PROGRESS, and ABORT messages are accepted only by that selected node/session.
6. All other nodes ignore the session's transfer messages.

Because the UID cannot fit in one frame, define a robust multi-frame UID-selection procedure, including transaction/session identifiers, timeout handling, incomplete UID rejection, and confirmation.

Once a session is established, keep the existing six-byte DATA payload and sequence/recovery mechanism unchanged wherever possible.

Ensure that two nodes cannot accidentally accept the same targeted upload or produce colliding ACKs.

### G. Firmware image packet transfer

Use the same proven transport principles for firmware images:

- Six-byte DATA payload.
- Bounded transfer windows.
- Sequence numbering.
- PROGRESS-based recovery.
- CRC32 verification.
- Explicit BEGIN/END or an equivalent well-defined firmware-specific image protocol.
- UID-targeted session.
- Separate firmware-update state machine.

Do not mix firmware image data with the graphics object directory format.

Firmware images need their own header and validation, but the underlying CAN transport should reuse the existing reliable transfer mechanism if technically suitable.

The bootloader must independently validate the complete firmware image before executing it.

### H. Host and node responsibilities

The host is responsible for:

- Selecting the correct UID.
- Maintaining the session.
- Sending bounded windows.
- Reading ACK/NAK responses.
- Requesting PROGRESS.
- Resending missing data.
- Verifying final commit.
- Recording the result for each node.

The node is responsible for:

- Matching the target UID.
- Rejecting frames outside the active session.
- Maintaining the expected sequence.
- Rejecting missing/out-of-order data.
- Reporting its actual accepted offset.
- Returning meaningful error codes.
- Verifying CRC32 and object length.
- Confirming successful completion.

Provide a message-by-message protocol table for the new UID/session layer and show how it wraps the existing BEGIN/DATA/END/PROGRESS mechanism.

Do not claim the transfer is reliable merely because the host has sent all frames. Reliability requires node confirmation and final verification.

## 11. Dedicated 500 kbit/s CAN programming platform — mandatory architecture

An important existing design decision must be preserved.

The project has two separate CAN operating environments:

**A. Normal elevator field network**
- 100 kbit/s.
- Used for normal elevator controller and landing-node communication.
- Must retain existing runtime CAN behaviour.
- Must not be switched to 500 kbit/s for programming.

**B. Dedicated programming/update CAN platform**
- 500 kbit/s.
- A separate CAN network dedicated to commissioning and updating landing nodes.
- Used for graphics-pack transfer, UID discovery, node selection, batch distribution, diagnostics during programming, and firmware updating.

This 500 kbit/s platform already exists in the project design and V2.56 bench-build documentation. Do not treat it as a new optional feature or merely a user-selectable bitrate on the live elevator bus.

### Requirements

1. Preserve the existing 500 kbit/s programming platform.
2. Keep the 100 kbit/s field configuration separate.
3. Maintain separate, clearly identified build configurations for bench/update and field operation.
4. The host programming tool must use the dedicated 500 kbit/s CAN interface and must clearly identify the selected platform.
5. Do not permit accidental programming at 500 kbit/s through the normal 100 kbit/s elevator network.
6. Do not change the field CAN bitrate when a node enters programming mode.
7. The bootloader must support the dedicated 500 kbit/s programming network if CAN firmware updates are implemented. Verify that its CAN initialization and timing are independent of application initialization.
8. Ensure that the application and bootloader agree on the update-platform bitrate and CAN message definitions.
9. Test graphics and firmware transfers using the dedicated 500 kbit/s platform, including large images, dropped frames, PROGRESS recovery, and multiple nodes.
10. Preserve the existing 100 kbit/s field firmware build and verify normal operation independently.

### Host tool

The programming tool should explicitly identify its connection as the dedicated update platform.

The operator must be able to discover nodes, select by UID, upload graphics, assign floors, and update firmware over this 500 kbit/s network.

Do not silently fall back to 100 kbit/s or automatically switch the physical network bitrate.

### Documentation

Update the architecture and installation documents to make the separation unambiguous:

- 500 kbit/s = dedicated programming/update CAN network.
- 100 kbit/s = normal elevator field CAN network.

The two networks must never be confused during installation or maintenance.

## 12. Deliverables

The final delivery must provide a complete, buildable, documented implementation of the new landing-node commissioning and update architecture.

### A. Technical documentation

1. **System architecture document**
   - UID-based permanent node identification.
   - Floor-number assignment and reassignment.
   - Two-stage commissioning process.
   - Separation between graphics-pack and firmware updates.
   - Separation between the 500 kbit/s programming network and the 100 kbit/s field network.
   - Application and bootloader responsibilities.

2. **CAN protocol specification**
   - Existing CAN IDs and packet format.
   - Existing six-byte DATA payload and 8-bit sequence mechanism.
   - BEGIN, BEGIN2, DATA, END, ABORT, ARM and PROGRESS operations.
   - Existing ACK/NAK and progress-response formats.
   - New UID discovery and selection protocol.
   - Session establishment, identification, timeout and cancellation.
   - Firmware-update preparation and bootloader communication.
   - Error codes and recovery behaviour.
   - Backward-compatibility considerations.

3. **Memory and Flash map**
   - Verified STM32F103R8T6 Flash layout.
   - Bootloader, application and configuration regions.
   - Application image limits.
   - Firmware image header and validity mechanism.
   - SRAM and Flash usage.

4. **Installation and recovery guide**
   - Connecting to the dedicated programming CAN network.
   - Discovering nodes by UID.
   - Uploading graphics before floor assignment.
   - Assigning and changing floor numbers.
   - Performing individual and batch updates.
   - Recovering from interrupted graphics or firmware updates.
   - Using the existing UART programming route as a recovery method.

### B. Firmware source

Deliver the complete modified source code, including:

- Updated application firmware.
- UID reading and identification implementation.
- UID-targeted CAN session management.
- Initial commissioning support for unassigned nodes.
- Floor assignment and reassignment.
- Existing graphics-pack transfer with the original packet structure preserved.
- Batch-transfer compatibility.
- Updated bootloader with CAN firmware-update support, if implemented.
- Image validation and recovery mechanisms.
- Updated configuration and Flash-map definitions.
- Separate 500 kbit/s programming and 100 kbit/s field configurations.

The existing UART bootloader recovery path and normal elevator CAN communication must remain functional.

### C. Host software and programming GUI

Provide updated host software supporting:

1. Node discovery and UID listing.
2. Individual node selection by UID.
3. Graphics-pack upload to an unassigned or assigned node.
4. Floor-number assignment and reassignment.
5. Batch graphics-pack distribution to selected nodes.
6. Individual firmware updates.
7. Batch firmware updates, performed sequentially.
8. Progress monitoring, final verification and retry of failed nodes.

The interface must display:

- UID.
- Assigned floor number or unassigned status.
- Firmware version.
- Graphics-pack status.
- Connection status.
- Current operation.
- Transfer progress.
- Final verification result.
- Error and recovery information.

The host must explicitly identify the dedicated 500 kbit/s programming platform. It must not silently switch to or confuse this network with the 100 kbit/s field network.

### D. Build outputs

Provide:

- Source build scripts.
- Dedicated 500 kbit/s programming firmware image.
- 100 kbit/s field firmware image.
- Updated bootloader binary.
- Application binary.
- Combined programming images, if required by the existing installation process.
- Build configuration files.
- Exact build version and identifier for every generated image.

Report actual Flash and RAM usage for each build, including remaining memory.

Do not present an old repository binary as a newly generated build.

### E. Test results

Provide test procedures and results, clearly distinguishing static analysis, software simulation and physical hardware testing.

At minimum, cover:

**Identity and commissioning**
- Discovery of an unassigned node by UID.
- UID identification with multiple nodes connected.
- Graphics upload before floor assignment.
- Floor assignment after graphics upload.
- Floor reassignment.
- Replacement of a node with a different UID.

**Graphics transfer**
- Single-node upload at 500 kbit/s.
- Large multi-megabyte graphics-pack transfer.
- Sequence wraparound.
- Missing and out-of-order DATA frames.
- PROGRESS-based recovery.
- CRC failure and retry.
- Final object commit verification.
- Batch upload to multiple nodes.
- Failure and retry of an individual node.

**Firmware updating**
- Firmware update to one selected UID.
- Other nodes remaining in normal operation.
- Valid and invalid image handling.
- Incorrect CRC and image length.
- Incompatible hardware/image rejection.
- Interrupted transfer.
- Power failure during internal Flash programming.
- Recovery through CAN.
- Recovery through UART.

**Network compatibility**
- Dedicated 500 kbit/s programming network.
- Normal 100 kbit/s field network.
- Verification that programming operations do not disrupt normal elevator communication.
- Verification that the application and bootloader use the correct programming bitrate.

### F. Changelog and final delivery package

Provide a complete project package containing:

- All modified source files.
- New source files.
- Host tools and GUI.
- Build scripts and configuration.
- Documentation.
- Generated firmware binaries.
- Test procedures and results.
- A file-by-file changelog explaining what changed and why.

The delivery must be reproducible: another engineer should be able to build the firmware and host tools from the delivered source.

### G. Acceptance criteria

The project is considered complete only when:

1. Every node can be identified independently by its factory UID.
2. Graphics can be uploaded before a floor number is assigned.
3. Floor numbers can be assigned or changed independently of UID.
4. Graphics packs can be distributed sequentially to selected nodes over the dedicated 500 kbit/s network.
5. The existing large-object transfer and PROGRESS recovery mechanism remains functional.
6. Firmware can be updated individually over the dedicated 500 kbit/s network.
7. An interrupted or invalid firmware update does not permanently disable the node's ability to recover.
8. UART recovery remains available.
9. Normal 100 kbit/s field operation remains compatible.
10. All claims of successful hardware operation are supported by actual hardware test results.

Do not claim completion based solely on successful compilation or simulation.

Do not flash physical hardware automatically. Deliver the implementation and test instructions for review before field deployment.
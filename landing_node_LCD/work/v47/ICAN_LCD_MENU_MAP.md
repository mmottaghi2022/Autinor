# iCAN LCD menu - what is on the wire, what the firmware says

Recorded 2026-12-28 15:31 from the live board through the dongle's WiFi UART bridge
(menu-20261228-152427.txt), cross-referenced with the decoded firmware wording
`D:\Projects\Autinor\tools\out\ican-fw-menutext.md` (image ICAN-V4.23 190130; the board reports
ICAN-V4.29 191025, so wording may differ slightly).

How the screen is fetched: poll `B` - the reply is the changed rows + an `F<n>` trailer
(see ICAN_MENU_PROTOCOL_2026-12-28.md section 11).

## Recorded screens


### screen 1  (15:24:28.185)

```
0Levels               
1.Main               0
2 Callback            
3 Out of service      
4 Altitudes           
5 Interdits           
6Return          Enter
row7 00000000000000000000000000FC0700000000
```

### screen 2  (15:24:30.566)

```
0Menu                 
1 Site configuration  
2 Commands            
3 Info & Visu.        
4 Assistance          
5 Board configuration 
6Return          Enter
row7 0000C0FFFF0000000000000000000000000000
```

### screen 3  (15:24:31.159)

```
0  14:04  28/12/2026  
1Mode: Fault          
2Level ?       0,00m/s
3Safeties: 1 6 8 10   
4Door: No connected   
5D61 Prog levels      
6                 Menu
row7 000000000000000000000000000E0000000000
```

### screen 4  (15:24:38.162)

```
0Site configuration   
1 Levels              
2 Doors               
3 Buttons             
4 Signaling           
5.Timers              
6Return          Enter
row7 0000C00F000000000000000000000000000000
```

### screen 5  (15:24:39.904)

```
0Site configuration   
1 Levels              
2 Doors               
3 Buttons             
4 Signaling           
5.Timers              
6Return          Enter
row7 00000000000000007F00000000000000000000
```

### screen 6  (15:24:40.758)

```
0Cabin                
1 Closure on order  No
2 Empty cabin       No
3                     
4                     
5                     
6Return          Enter
row7 0000C0FF3F0000000000000000000000000000
```

### screen 7  (15:24:43.642)

```
0Closure on order     
1quick close by       
2pressing sending     
3cabin                
4  No                 
5  Yes                
6Cancel          Enter
row7 00000000000000000000C00000000000000000
```

### screen 8  (15:24:44.222)

```
0Cabin                
1 Closure on order  No
2 Empty cabin       No
3                     
4                     
5                     
6Return          Enter
row7 0000C0FF3F0000000000000000000000000000
```

### screen 9  (15:24:44.800)

```
0Closure on order     
1quick close by       
2pressing sending     
3cabin                
4  No                 
5  Yes                
6Cancel          Enter
row7 00000000000000000000C00000000000000000
```

### screen 10  (15:25:51.032)

```
0Buttons              
1 Cabin               
2 At levels           
3 Mode      Collective
4 Hiding buttons      
5                     
6Return          Enter
row7 0000C007000000000000000000000000000000
```

### screen 11  (15:25:51.525)

```
0Menu                 
1 Site configuration  
2 Commands            
3 Info & Visu.        
4 Assistance          
5 Board configuration 
6Return          Enter
row7 0000C0FFFF0000000000000000000000000000
```

### screen 12  (15:25:52.001)

```
0  14:06  28/12/2026  
1Mode: Fault          
2Level ?       0,00m/s
3Safeties: 1 6 8 10   
4Door: No connected   
5D61 Prog levels      
6                 Menu
row7 000000000000000000000000000E0000000000
```

### screen 13  (15:26:02.314)

```
0Menu                 
1 Site configuration  
2 Commands            
3 Info & Visu.        
4 Assistance          
5 Board configuration 
6Return          Enter
row7 0000C0FFFF0000000000000000000000000000
```

### screen 14  (15:26:02.784)

```
0Top level            
1Highest level of the 
2duplex               
3  12                 
4                     
5                     
6Cancel          Enter
row7 00000000000000801F00000000000000000000
```

### screen 15  (15:26:03.261)

```
0Levels               
1 Top level         12
2 Bottom level       0
3 Main               0
4 Callback            
5.Out of service      
6Return          Enter
row7 0000C07F000000000000000000000000000000
```

### screen 16  (15:26:03.803)

```
0Top level            
1Highest level of the 
2duplex               
3  12                 
4                     
5                     
6Cancel          Enter
row7 00000000000000801F00000000000000000000
```

### screen 17  (15:26:05.635)

```
0Levels               
1 Top level         12
2 Bottom level       0
3 Main               0
4 Callback            
5.Out of service      
6Return          Enter
row7 0000C07F000000000000000000000000000000
```

### screen 18  (15:26:06.088)

```
0Top level            
1Highest level of the 
2duplex               
3  12                 
4                     
5                     
6Cancel          Enter
row7 00000000000000801F00000000000000000000
```

### screen 19  (15:26:08.474)

```
0Levels               
1 Top level         12
2 Bottom level       0
3 Main               0
4 Callback            
5.Out of service      
6Return          Enter
row7 0000C07F000000000000000000000000000000
```

### screen 20  (15:26:09.036)

```
0  14:06  28/12/2026  
1Mode: Fault          
2Level ?       0,00m/s
3Safeties: 1 6 8 10   
4Door: No connected   
5D61 Prog levels      
6                 Menu
row7 000000000000000000000000000E0000000000
```

### screen 21  (15:26:20.172)

```
0Menu                 
1 Site configuration  
2 Commands            
3 Info & Visu.        
4 Assistance          
5 Board configuration 
6Return          Enter
row7 0000C0FFFF0000000000000000000000000000
```

### screen 22  (15:26:20.652)

```
0Top level            
1Highest level of the 
2duplex               
3  12                 
4                     
5                     
6Cancel          Enter
row7 00000000000000801F00000000000000000000
```

### screen 23  (15:26:21.213)

```
0Levels               
1 Top level         12
2 Bottom level       0
3 Main               0
4 Callback            
5.Out of service      
6Return          Enter
row7 0000C07F000000000000000000000000000000
```

### screen 24  (15:26:25.772)

```
0Menu                 
1 Site configuration  
2 Commands            
3 Info & Visu.        
4 Assistance          
5 Board configuration 
6Return          Enter
row7 0000C0FFFF0000000000000000000000000000
```

### screen 25  (15:26:26.352)

```
0  14:06  28/12/2026  
1Mode: Fault          
2Level ?       0,00m/s
3Safeties: 1 6 8 10   
4Door: No connected   
5D61 Prog levels      
6                 Menu
row7 000000000000000000000000000E0000000000
```

## Firmware strings for the labels seen on the LCD

| label on the LCD | firmware offset | kind | firmware text |
|---|---|---|---|
| Site configuration | `0x392A3` | label-pair | Site configuration |
| Commands | `0x39D8F` | label | Commands |
| Info & Visu. | `0x39DC7` | description | Info & Visu.Calls and Sends |
| Assistance | `0x39E20` | label | Assistance |
| Board configuration | `0x39D1B` | label-pair | Board configuration |
| Levels | `0x392B5` | label-pair | Levels number |
| Doors | `0x38C17` | label-pair | Doors Closed |
| Buttons | `0x39747` | label | Buttons |
| Signaling | `0x39947` | label | Signaling |
| Timers | `0x39A2C` | label | Timers |
| Top level | `0x392C2` | label-pair | Top level |
| Bottom level | `0x392E6` | label-pair | Bottom level |
| Main | `0x38E59` | label-pair | Mains voltage |
| Callback | `0x393C0` | label | Callback |
| Out of service | `0x38ECD` | description | Out of service |
| Altitudes | `0x393D5` | label | Altitudes |
| Interdits | `0x3B8EE` | label | Interdits |
| Closure on order | `0x3975B` | description | Closure on orderquick close by pressing sending cabin |
| Empty cabin | `0x3A198` | label-pair | Empty cabin |
| Hiding buttons | `0x39939` | label-pair | Hiding buttons |
| Mode | `0x389D0` | label | Mode |
| Safeties | `0x38A69` | label | Safeties |
| Prog levels | `0x38F5F` | label-pair | Prog levels |
| Return | `0x3929D` | label | Return |
| Cancel | `0x38C7B` | label | Cancelnext |
| Enter | `0x38C76` | label | Enter |
| Menu | `0x39294` | label | Menu |



## row 7 is the highlight map (decoded 2026-12-28 16:40)

The 38 hex chars of row 7 are a **152-bit attribute bitmap**: the set bits are *exactly* the text that
the controller draws highlighted (the selected item, or the value being edited).

```
bit index = row * 21 + (col - 1)        rows 0..6, cols 1..21   (col 0 = the row number)
bit 0 is the LSB of the first hex byte  (byte = bit >> 3, mask = 1 << (bit & 7))
```

Proof: pressing `↓` on the Menu page changes **only** row 7 (the text stays the same) and the runs are:

| row7 | bits | decodes to |
|---|---|---|
| `0000C0FFFF0000000000000000000000000000` | 22..39 (18) | row 1, col 2 -> **Site configuration** |
| `0000000000F807000000000000000000000000` | 43..50 (8) | row 2, col 2 -> **Commands** |
| `0000000000000000FF0F000000000000000000` | 64..75 (12) | row 3, col 2 -> **Info & Visu.** |
| `00000000000000000000000000FCFF1F000000` | 106..124 (19) | row 5, col 2 -> **Board configuration** |
| status page `000000000000000000000000000E0000000000` | 105..107 (3) | row 5, col 1 -> **D61** |
| Levels page `0000C07F000000000000000000000000000000` | 22..30 (9) | row 1, col 2 -> **Top level** |
| "Top level" edit page `00000000000000801F00000000000000000000` | 63..68 (6) | row 3, col 1 -> the `  12` value field |

Every length is the character count of the highlighted word: `Site configuration` 18, `Commands` 8,
`Info & Visu.` 12, `Board configuration` 19, `Top level` 9, `D61` 3; every start is row*21+(col-1).

The `.` in column 1 of a row (`5.Out of service`) is **not** the selection: on the Levels page the
selection is on `Top level` (row 7 says so) while the dot sits on `Out of service`.

The GUI draws it as a filled bar (`<span class="hl">`) in both the `/menu` page and the LCD tab.

## The keys (B frame) - see ICAN_MENU_PROTOCOL section 12

`B001` up, `B002` down, `B004` enter/OK, `B008` back, `B010` menu, `B000` = no key (plain poll).
In the GUI: up / down / Enter / Esc / Tab (or Home = menu) and a row of buttons under the screen.


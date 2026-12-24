//
//  WQHideMDM.h
//  WQ Files
//
//  "Hide MDM": restores the ConfigurationProfiles folder of the
//  systemgroup.com.apple.configurationprofiles system group from the clean
//  copy bundled in the app (ConfigurationProfiles.zip, taken from a device
//  that is not enrolled in MDM). Works through worse_query (including the
//  App Group Caches race on iOS 27.3+).
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// /private/var/containers/Shared/SystemGroup/
// systemgroup.com.apple.configurationprofiles/Library/ConfigurationProfiles
extern NSString *const kWQHideMDMTargetRoot;

// Unpacks the bundled ConfigurationProfiles.zip into a local temporary folder
// and writes every file over the target one: existing files are overwritten
// in place (same inode, owner and xattrs; the previous contents go to File
// Backups first), missing folders and files are created. Each written file is
// read back and compared. Returns YES only when every file matched; then
// *written (may be NULL) is how many files were restored. On failure
// *errorText says what went wrong; files not yet written are left as they
// were. Blocks (network-free but does disk I/O): call off the main thread.
BOOL wq_hidemdm_restore(NSUInteger *_Nullable written, NSString *_Nullable *_Nullable errorText);

NS_ASSUME_NONNULL_END

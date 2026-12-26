//
//  LNCertificates.h
//  Extensions
//
//  Created by Léo Natan on 12/26/26.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Safari only. Adds exporting to the certificate sheet, as a button and as a context menu of its list of certificates.
void LNCertificatesInstallSafariExport(void);

// Keychain Access only. Shows certificate files in a window with an Install button when they're opened, instead of
// importing them right away.
void LNCertificatesInstallKeychainAccessPreview(void);

NS_ASSUME_NONNULL_END

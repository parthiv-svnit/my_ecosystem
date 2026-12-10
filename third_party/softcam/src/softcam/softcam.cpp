#include "softcam.h"

#include <olectl.h>
#include <string>
#include <initguid.h>

#include <softcamcore/DShowSoftcam.h>
#include <softcamcore/SenderAPI.h>


// Ecosystem: its own class id and name, so it never collides with another softcam-based app.
// {79D2820C-3DF9-4CCB-8D41-2807AA219C54}
DEFINE_GUID(CLSID_DShowSoftcam,
0x79d2820c, 0x3df9, 0x4ccb, 0x8d, 0x41, 0x28, 0x07, 0xaa, 0x21, 0x9c, 0x54);


namespace {

// Setup data

const wchar_t FILTER_NAME[] = L"Ecosystem Camera";
const GUID &FILTER_CLASSID = CLSID_DShowSoftcam;

const AMOVIESETUP_MEDIATYPE s_pin_types[] =
{
    {
        &MEDIATYPE_Video,       // Major type
        &MEDIASUBTYPE_NULL      // Minor type
    }
};

const AMOVIESETUP_PIN s_pins[] =
{
    {
        const_cast<LPWSTR>(L"Output"),  // Pin string name
        FALSE,                  // Is it rendered
        TRUE,                   // Is it an output
        FALSE,                  // Can we have none
        FALSE,                  // Can we have many
        &CLSID_NULL,            // Connects to filter
        NULL,                   // Connects to pin
        1,                      // Number of types
        s_pin_types             // Pin details
    }
};

const REGFILTER2 s_reg_filter2 =
{
    1,
    MERIT_DO_NOT_USE,
    1,
    s_pins
};

CUnknown * WINAPI CreateSoftcamInstance(LPUNKNOWN lpunk, HRESULT *phr)
{
    return softcam::Softcam::CreateInstance(lpunk, FILTER_CLASSID, phr);
}

} // namespace

// COM global table of objects in this dll

CFactoryTemplate g_Templates[] =
{
    {
        FILTER_NAME,
        &FILTER_CLASSID,
        &CreateSoftcamInstance,
        NULL,
        nullptr
    }
};
int g_cTemplates = sizeof(g_Templates) / sizeof(g_Templates[0]);


STDAPI DllRegisterServer()
{
    HRESULT hr = AMovieDllRegisterServer2(TRUE);
    if (FAILED(hr))
    {
        return hr;
    }
    hr = CoInitialize(nullptr);
    if (FAILED(hr))
    {
        return hr;
    }
    do
    {
        IFilterMapper2 *pFM2 = nullptr;
        hr = CoCreateInstance(
                CLSID_FilterMapper2, nullptr, CLSCTX_INPROC_SERVER,
                IID_IFilterMapper2, (void**)&pFM2);
        if (FAILED(hr))
        {
            break;
        }
        pFM2->UnregisterFilter(
                &CLSID_VideoInputDeviceCategory,
                0,
                FILTER_CLASSID);
        hr = pFM2->RegisterFilter(
                FILTER_CLASSID,
                FILTER_NAME,
                0,
                &CLSID_VideoInputDeviceCategory,
                FILTER_NAME,
                &s_reg_filter2);
        pFM2->Release();
    } while (0);
    CoFreeUnusedLibraries();
    CoUninitialize();
    return hr;
}

STDAPI DllUnregisterServer()
{
    HRESULT hr = AMovieDllRegisterServer2(FALSE);
    if (FAILED(hr))
    {
        return hr;
    }
    hr = CoInitialize(nullptr);
    if (FAILED(hr))
    {
        return hr;
    }
    do
    {
        IFilterMapper2 *pFM2 = nullptr;
        hr = CoCreateInstance(
                CLSID_FilterMapper2, nullptr, CLSCTX_INPROC_SERVER,
                IID_IFilterMapper2, (void**)&pFM2);
        if (FAILED(hr))
        {
            break;
        }
        hr = pFM2->UnregisterFilter(
                &CLSID_VideoInputDeviceCategory,
                FILTER_NAME,
                FILTER_CLASSID);
        pFM2->Release();
    } while (0);
    CoFreeUnusedLibraries();
    CoUninitialize();
    return hr;
}

// Ecosystem: registration for this Windows user only, so no administrator is needed:
// `regsvr32 /n /i:user softcam.dll` (`/u` to remove), or DllInstall(TRUE, L"user") directly.
// The same keys as DllRegisterServer, under HKCU\Software\Classes, which programs running as
// this user see as part of HKEY_CLASSES_ROOT.

// IAMFilterData (axextend.idl; no longer in the SDK's headers): DirectShow's own encoding of a
// REGFILTER2 into the "FilterData" value that IFilterMapper2::RegisterFilter would write.
MIDL_INTERFACE("97f7c4d4-547b-4a5f-8332-536430ad2e4d")
IEcoAMFilterData : public IUnknown
{
public:
    virtual HRESULT STDMETHODCALLTYPE ParseFilterData(BYTE *rgbFilterData, ULONG cb, BYTE **prgbRegFilter2) = 0;
    virtual HRESULT STDMETHODCALLTYPE CreateFilterData(REGFILTER2 *prf2, BYTE **prgbFilterData, ULONG *pcb) = 0;
};

namespace {

const wchar_t kClasses[] = L"Software\\Classes\\CLSID\\";

std::wstring guidString(const GUID& g)
{
    wchar_t buf[64] = {};
    StringFromGUID2(g, buf, 64);
    return buf;
}

LSTATUS setString(HKEY key, const wchar_t* name, const std::wstring& value)
{
    return RegSetValueExW(key, name, 0, REG_SZ,
            reinterpret_cast<const BYTE*>(value.c_str()),
            static_cast<DWORD>((value.size() + 1) * sizeof(wchar_t)));
}

std::wstring instanceKey()
{
    return kClasses + guidString(CLSID_VideoInputDeviceCategory) + L"\\Instance\\" + guidString(FILTER_CLASSID);
}

HRESULT unregisterForUser()
{
    LSTATUS a = RegDeleteTreeW(HKEY_CURRENT_USER, instanceKey().c_str());
    LSTATUS b = RegDeleteTreeW(HKEY_CURRENT_USER, (kClasses + guidString(FILTER_CLASSID)).c_str());
    bool ok = (a == ERROR_SUCCESS || a == ERROR_FILE_NOT_FOUND) && (b == ERROR_SUCCESS || b == ERROR_FILE_NOT_FOUND);
    return ok ? S_OK : HRESULT_FROM_WIN32(a != ERROR_SUCCESS ? a : b);
}

HRESULT registerForUser()
{
    wchar_t path[MAX_PATH] = {};
    DWORD n = GetModuleFileNameW(g_hInst, path, MAX_PATH);
    if (n == 0 || n >= MAX_PATH)
    {
        return E_FAIL;
    }
    unregisterForUser();

    HKEY key = nullptr;
    LSTATUS st = RegCreateKeyExW(HKEY_CURRENT_USER, (kClasses + guidString(FILTER_CLASSID)).c_str(),
            0, nullptr, 0, KEY_WRITE, nullptr, &key, nullptr);
    if (st != ERROR_SUCCESS)
    {
        return HRESULT_FROM_WIN32(st);
    }
    setString(key, nullptr, FILTER_NAME);
    HKEY server = nullptr;
    st = RegCreateKeyExW(key, L"InprocServer32", 0, nullptr, 0, KEY_WRITE, nullptr, &server, nullptr);
    if (st == ERROR_SUCCESS)
    {
        setString(server, nullptr, path);
        setString(server, L"ThreadingModel", L"Both");
        RegCloseKey(server);
    }
    RegCloseKey(key);
    if (st != ERROR_SUCCESS)
    {
        return HRESULT_FROM_WIN32(st);
    }

    st = RegCreateKeyExW(HKEY_CURRENT_USER, instanceKey().c_str(),
            0, nullptr, 0, KEY_WRITE, nullptr, &key, nullptr);
    if (st != ERROR_SUCCESS)
    {
        return HRESULT_FROM_WIN32(st);
    }
    setString(key, L"CLSID", guidString(FILTER_CLASSID));
    setString(key, L"FriendlyName", FILTER_NAME);

    HRESULT init = CoInitialize(nullptr);
    IEcoAMFilterData *fd = nullptr;
    if (SUCCEEDED(CoCreateInstance(CLSID_FilterMapper2, nullptr, CLSCTX_INPROC_SERVER,
            __uuidof(IEcoAMFilterData), reinterpret_cast<void**>(&fd))))
    {
        BYTE *data = nullptr;
        ULONG cb = 0;
        if (SUCCEEDED(fd->CreateFilterData(const_cast<REGFILTER2*>(&s_reg_filter2), &data, &cb)) && data)
        {
            RegSetValueExW(key, L"FilterData", 0, REG_BINARY, data, cb);
            CoTaskMemFree(data);
        }
        fd->Release();
    }
    if (SUCCEEDED(init))
    {
        CoUninitialize();
    }
    RegCloseKey(key);
    return S_OK;
}

} // namespace

STDAPI DllInstall(BOOL bInstall, PCWSTR pszCmdLine)
{
    if (pszCmdLine && _wcsicmp(pszCmdLine, L"user") == 0)
    {
        return bInstall ? registerForUser() : unregisterForUser();
    }
    return bInstall ? DllRegisterServer() : DllUnregisterServer();
}

extern "C" BOOL WINAPI DllEntryPoint(HINSTANCE, ULONG, LPVOID);

BOOL APIENTRY DllMain(HANDLE hModule, DWORD  dwReason, LPVOID lpReserved)
{
    return DllEntryPoint((HINSTANCE)(hModule), dwReason, lpReserved);
}


//
// Softcam Sender API
//

extern "C" scCamera scCreateCamera(int width, int height, float framerate)
{
    return softcam::sender::CreateCamera(width, height, framerate);
}

extern "C" void     scDeleteCamera(scCamera camera)
{
    return softcam::sender::DeleteCamera(camera);
}

extern "C" void     scSendFrame(scCamera camera, const void* image_bits)
{
    return softcam::sender::SendFrame(camera, image_bits);
}

extern "C" bool     scWaitForConnection(scCamera camera, float timeout)
{
    return softcam::sender::WaitForConnection(camera, timeout);
}

extern "C" bool     scIsConnected(scCamera camera)
{
    return softcam::sender::IsConnected(camera);
}
